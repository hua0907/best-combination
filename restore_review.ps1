<#
.SYNOPSIS
从 GitHub 恢复「立即复盘」代码和已发布的分钟行情快照。
.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File .\restore_review.ps1
.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File .\restore_review.ps1 -CheckOnly
#>
[CmdletBinding()]
param(
    [ValidatePattern('^data-\d{4}-\d{2}-\d{2}-r[1-9]\d*$')]
    [string]$Snapshot = 'data-2026-11-27-r1',
    [switch]$CheckOnly
)

$ErrorActionPreference = 'Stop'
$ReviewUrl = 'https://github.com/hua0907/best-combination.git'
$DataUrl = 'https://github.com/hua0907/best-combination-data.git'
$DataApi = 'https://api.github.com/repos/hua0907/best-combination-data'
$ReviewPackages = [ordered]@{
    numpy = '1.26.4'; pandas = '2.2.0'; scipy = '1.15.3'
    pyarrow = '25.0.0'; pytdx = '1.72'; eltdx = '3.2.2'
}

function Invoke-Git([string]$Git, [string[]]$Arguments) {
    & $Git @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Git 操作失败（退出码 $LASTEXITCODE）。" }
}

function Assert-PlainItem([string]$Path, [switch]$Directory) {
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.PSIsContainer -ne [bool]$Directory -or
        ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "路径的类型不符合预期或是链接：$Path"
    }
}

function Sync-ReviewCode([string]$Git, [string]$Review) {
    $newClone = !(Test-Path -LiteralPath $Review)
    if ($newClone) {
        Invoke-Git $Git @('clone', '--single-branch', '--branch', 'main', $ReviewUrl, $Review) | Out-Host
    }
    Assert-PlainItem $Review -Directory
    $top = Invoke-Git $Git @('-C', $Review, 'rev-parse', '--show-toplevel')
    $remote = Invoke-Git $Git @('-C', $Review, 'remote', 'get-url', 'origin')
    if ([IO.Path]::GetFullPath($top) -ne $Review -or
        $remote -notin @($ReviewUrl, $ReviewUrl.Substring(0, $ReviewUrl.Length - 4))) {
        throw "现有目录的 Git 仓库与预期不符：$Review"
    }
    $branch = Invoke-Git $Git @('-C', $Review, 'branch', '--show-current')
    $changes = @(Invoke-Git $Git @('-C', $Review, 'status', '--porcelain'))
    if (!$newClone -and $branch -eq 'main' -and !$changes.Count) {
        Invoke-Git $Git @('-C', $Review, 'fetch', 'origin', 'main') | Out-Host
        & $Git -C $Review merge-base --is-ancestor HEAD FETCH_HEAD
        if ($LASTEXITCODE -eq 0) {
            Invoke-Git $Git @('-C', $Review, 'merge', '--ff-only', 'FETCH_HEAD') | Out-Host
        } elseif ($LASTEXITCODE -eq 1) {
            Write-Warning "本地 main 有独立提交，保留现有代码：$Review"
        } else { throw '无法比较本地与远端复盘代码。' }
    } elseif (!$newClone) {
        Write-Warning "保留现有代码（当前分支或工作区有本地改动）：$Review"
    }
    $commit = Invoke-Git $Git @('-C', $Review, 'rev-parse', '--short', 'HEAD')
    Write-Host "复盘代码：$Review（$commit）"
}

function New-RestoreHttpClient {
    Add-Type -AssemblyName System.Net.Http
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.AllowAutoRedirect = $false
    $client = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromMinutes(10)
    $client.DefaultRequestHeaders.UserAgent.ParseAdd('best-combination-restore/1.0')
    return $client
}

function Get-GitHubResponse($Client, [uri]$Uri, [string]$Token, [string]$Accept) {
    if ($Uri.Scheme -ne 'https' -or $Uri.Port -ne 443 -or $Uri.Host -ne 'api.github.com') {
        throw '拒绝向非 GitHub API 地址发送凭据。'
    }
    $request = New-Object System.Net.Http.HttpRequestMessage([Net.Http.HttpMethod]::Get, $Uri)
    try {
        $request.Headers.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue('Bearer', $Token)
        $request.Headers.Accept.ParseAdd($Accept)
        $request.Headers.Add('X-GitHub-Api-Version', '2022-11-28')
        return $Client.SendAsync($request, [Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
    } finally {
        $request.Dispose()
    }
}

function Get-GitHubJson($Client, [string]$Uri, [string]$Token) {
    $response = Get-GitHubResponse $Client $Uri $Token 'application/vnd.github+json'
    try {
        if (!$response.IsSuccessStatusCode) { throw "GitHub API 返回 HTTP $([int]$response.StatusCode)：$Uri" }
        return ConvertFrom-Json -InputObject $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
    } finally {
        $response.Dispose()
    }
}

function Save-HttpResponse($Response, [string]$Path) {
    if (!$Response.IsSuccessStatusCode) { throw "下载失败（HTTP $([int]$Response.StatusCode)）。" }
    $output = [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
    $deadline = New-Object Threading.CancellationTokenSource([TimeSpan]::FromMinutes(30))
    try {
        $inputStream = $Response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
        try {
            [void]$inputStream.CopyToAsync($output, 1MB, $deadline.Token).GetAwaiter().GetResult()
        } finally { $inputStream.Dispose() }
    } finally {
        $deadline.Dispose()
        $output.Dispose()
    }
}

function Save-ReleaseAsset($Client, [string]$Token, $Asset, [string]$Path) {
    $response = Get-GitHubResponse $Client "$DataApi/releases/assets/$([long]$Asset.id)" $Token 'application/octet-stream'
    try {
        if ([int]$response.StatusCode -in @(301, 302, 303, 307, 308)) {
            $download = $response.Headers.Location
            if ($null -eq $download -or !$download.IsAbsoluteUri -or $download.Scheme -ne 'https' -or
                $download.Port -ne 443 -or $download.Host -notin @('release-assets.githubusercontent.com', 'objects.githubusercontent.com')) {
                throw 'GitHub 返回了意外的附件下载地址。'
            }
            $response.Dispose()
            $response = $Client.GetAsync($download, [Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        }
        Save-HttpResponse $response $Path
    } finally { $response.Dispose() }
}

function Test-FileDigest([string]$Path, [long]$Size, [string]$Digest) {
    Assert-PlainItem $Path
    return (Get-Item -LiteralPath $Path).Length -eq $Size -and
        (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -eq $Digest
}

function Get-DataManifest($Client, [string]$Token, [string]$Tag) {
    $record = Get-GitHubJson $Client "$DataApi/contents/manifest.json?ref=refs/tags/$Tag" $Token
    if ($record.encoding -ne 'base64') { throw 'GitHub 清单格式不符合预期。' }
    $json = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($record.content))
    return ConvertFrom-Json -InputObject $json
}

function Get-RestorePackages($Manifest, $Release, [string]$Tag, [string]$Data) {
    if ($Release.draft -or $Release.tag_name -cne $Tag -or $Manifest.archive_format -ne '7z') {
        throw '指定的数据版本未发布，或归档格式不符。'
    }
    $assets = @{}
    foreach ($asset in $Release.assets) {
        if ($assets.ContainsKey($asset.name)) { throw "Release 有重复附件：$($asset.name)" }
        $assets[$asset.name] = $asset
    }
    $names = @{}
    $archiveNames = @{}
    $conflicts = @()
    $packages = @(
        foreach ($package in $Manifest.archives) {
            if ($package.month -notmatch '^\d{4}-(0[1-9]|1[0-2])$' -or
                $package.file -cne "data-$($package.month).7z" -or $archiveNames.ContainsKey($package.file)) {
                throw '清单中有非法或重复的月份包名。'
            }
            $archiveNames[$package.file] = $true
            $asset = $assets[$package.file]
            if (!$asset -or $asset.state -ne 'uploaded' -or [long]$package.size_bytes -le 0 -or
                [long]$package.size_bytes -ge 2GB -or [long]$asset.size -ne [long]$package.size_bytes -or
                $package.sha256 -notmatch '^[a-fA-F0-9]{64}$' -or $asset.digest -ne "sha256:$($package.sha256)") {
                throw "Release 附件与标签清单不一致：$($package.file)"
            }
            if (!@($package.files).Count -or $null -eq $package.files) { throw "归档清单为空：$($package.file)" }
            $missing = @(
                foreach ($file in $package.files) {
                    if ($file.file -notmatch '^\d{4}-\d{2}-\d{2}\.csv$' -or
                        !$file.file.StartsWith("$($package.month)-") -or $names.ContainsKey($file.file) -or
                        [long]$file.size_bytes -le 0 -or $file.sha256 -notmatch '^[a-fA-F0-9]{64}$') {
                        throw "清单中有非法或重复的 CSV 项：$($file.file)"
                    }
                    $names[$file.file] = $true
                    $destination = Join-Path $Data $file.file
                    if (!(Test-Path -LiteralPath $destination)) {
                        $file
                    } elseif (!(Test-FileDigest $destination $file.size_bytes $file.sha256)) {
                        $conflicts += $file.file
                    }
                }
            )
            [pscustomobject]@{ Package = $package; Asset = $asset; Missing = $missing }
        }
    )
    if (!$packages.Count -or $names.Count -ne $Manifest.source_file_count) { throw '清单中的文件总数不符。' }
    if ($conflicts.Count) { throw ('这些同名 CSV 的内容不同，已保留，请核对版本：' + ($conflicts -join '、')) }
    return $packages
}

function Get-7Zip([string]$Work, $Client) {
    $found = Get-Command 7z.exe, 7zr.exe, 7za.exe -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($found) { return $found.Source }
    foreach ($path in @("$env:ProgramFiles\7-Zip\7z.exe", "$env:ProgramFiles\Docker\Docker\7zr.exe")) {
        if (Test-Path -LiteralPath $path -PathType Leaf) { return $path }
    }
    Write-Host '正在从 7-Zip 官方 Release 下载便携解压工具…'
    $uri = [uri]'https://github.com/ip7z/7zip/releases/download/26.06/7zr.exe'
    $response = $Client.GetAsync($uri, [Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
    try {
        if ([int]$response.StatusCode -in @(301, 302, 303, 307, 308)) {
            $download = $response.Headers.Location
            if ($null -eq $download -or !$download.IsAbsoluteUri -or $download.Scheme -ne 'https' -or
                $download.Port -ne 443 -or $download.Host -ne 'release-assets.githubusercontent.com') {
                throw '7-Zip 下载地址不符合预期。'
            }
            $response.Dispose()
            $response = $Client.GetAsync($download, [Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        }
        $exe = Join-Path $Work '7zr.exe'
        Save-HttpResponse $response $exe
        if ((Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash -ne
            'e80db2dad715a6c5adabe292d31ed54e11f4e9b99ca349827b50573b175891bc') {
            throw '便携 7-Zip 的 SHA-256 与官方发布值不一致。'
        }
        return $exe
    } finally { $response.Dispose() }
}

function Expand-VerifiedMonth([string]$SevenZip, [string]$Archive, [string]$Stage, $Files) {
    $details = @(& $SevenZip l -ba -slt $Archive)
    if ($LASTEXITCODE -ne 0 -or @($details | Where-Object { $_ -match '^(?:(?:Symbolic Link|Hard Link) = |(?:Folder|Anti) = \+$)' }).Count) {
        throw "压缩包无法读取或包含链接、目录等异常条目：$Archive"
    }
    $listing = @($details | Where-Object { $_ -match '^Path = ' } | ForEach-Object { $_.Substring(7) })
    if (($listing.Count -ne @($Files).Count) -or
        @(Compare-Object ($listing | Sort-Object) (@($Files.file) | Sort-Object) -CaseSensitive).Count) {
        throw "压缩包内的路径与清单不符：$Archive"
    }
    & $SevenZip x -y "-o$Stage" $Archive | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "解压失败：$Archive" }
    $restored = @(Get-ChildItem -LiteralPath $Stage -Force)
    if ($restored.Count -ne @($Files).Count) { throw "解压后的文件数量不符：$Archive" }
    foreach ($file in $Files) {
        if (!(Test-FileDigest (Join-Path $Stage $file.file) $file.size_bytes $file.sha256)) {
            throw "解压后的 CSV 校验失败：$($file.file)"
        }
    }
}

function Install-VerifiedFile([string]$Stage, [string]$Data, $File) {
    $destination = Join-Path $Data $File.file
    try {
        [IO.File]::Move((Join-Path $Stage $File.file), $destination)
    } catch [IO.IOException] {
        if (!(Test-Path -LiteralPath $destination) -or
            !(Test-FileDigest $destination $File.size_bytes $File.sha256)) { throw }
    }
}

function Remove-RestoreStage([string]$Parent, [string]$Stage) {
    $resolved = (Resolve-Path -LiteralPath $Stage).ProviderPath
    Assert-PlainItem $resolved -Directory
    $actualParent = [IO.Path]::GetDirectoryName($resolved)
    if ($resolved -ne $Stage -or $actualParent.TrimEnd('\') -ne $Parent.TrimEnd('\')) {
        throw "临时目录超出预期路径：$Stage"
    }
    Remove-Item -LiteralPath $resolved -Recurse -Force
}

function Restore-MinuteData([string]$Git, [string]$Root, [string]$Data, [string]$Tag) {
    Invoke-Git $Git @('ls-remote', '--exit-code', $DataUrl, "refs/tags/$Tag") | Out-Null
    $record = "protocol=https`nhost=github.com`npath=hua0907/best-combination-data.git`n`n" | & $Git credential fill
    $tokenLine = $record | Where-Object { $_ -like 'password=*' } | Select-Object -First 1
    if ($LASTEXITCODE -ne 0 -or !$tokenLine) { throw '请先通过 Git Credential Manager 登录有数据仓库读取权限的 GitHub 账号。' }
    $token = $tokenLine.Substring(9)
    $client = New-RestoreHttpClient
    try {
        $manifest = Get-DataManifest $client $token $Tag
        $release = Get-GitHubJson $client "$DataApi/releases/tags/$Tag" $token
        $packages = @(Get-RestorePackages $manifest $release $Tag $Data)
        $pending = @($packages | Where-Object { $_.Missing.Count })
        if ($pending.Count) {
            $required = ($pending | ForEach-Object { $_.Missing } | Measure-Object size_bytes -Sum).Sum
            $scratch = ($pending | ForEach-Object {
                [long]$_.Package.size_bytes + ($_.Package.files | Measure-Object size_bytes -Sum).Sum
            } | Measure-Object -Maximum).Maximum
            $drive = New-Object IO.DriveInfo([IO.Path]::GetPathRoot($Root))
            if ($drive.AvailableFreeSpace -lt ($required + $scratch)) {
                throw ('磁盘空间不足。当前还需要约 {0:N1} GiB（含解压暂存）。' -f (($required + $scratch) / 1GB))
            }
            if (!(Test-Path -LiteralPath $Data)) { New-Item -ItemType Directory -Path $Data | Out-Null }
            Assert-PlainItem $Data -Directory
            $work = Join-Path $Root ('.review-restore-' + [Guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $work | Out-Null
            try {
                $sevenZip = Get-7Zip $work $client
                foreach ($entry in $pending) {
                    $package = $entry.Package
                    $monthStage = Join-Path $work $package.month
                    New-Item -ItemType Directory -Path $monthStage | Out-Null
                    $archive = Join-Path $monthStage $package.file
                    $unpacked = Join-Path $monthStage 'unpacked'
                    New-Item -ItemType Directory -Path $unpacked | Out-Null
                    Write-Host "下载并校验：$($package.file)"
                    for ($attempt = 1; $attempt -le 3; $attempt++) {
                        try {
                            Save-ReleaseAsset $client $token $entry.Asset $archive
                            if (!(Test-FileDigest $archive $package.size_bytes $package.sha256)) {
                                throw "压缩包 SHA-256 或大小不符：$($package.file)"
                            }
                            break
                        } catch {
                            if ($attempt -eq 3) { throw }
                            if (Test-Path -LiteralPath $archive) { [IO.File]::Delete($archive) }
                            Write-Warning "下载未通过，正在重试 $($package.file)（第 $($attempt + 1) 次）。"
                            Start-Sleep -Seconds $attempt
                        }
                    }
                    Expand-VerifiedMonth $sevenZip $archive $unpacked $package.files
                    Assert-PlainItem $Data -Directory
                    foreach ($file in $entry.Missing) { Install-VerifiedFile $unpacked $Data $file }
                    Write-Host "已恢复 $($entry.Missing.Count) 份 CSV：$($package.month)"
                    Remove-RestoreStage $work $monthStage
                }
            } finally { Remove-RestoreStage $Root $work }
        }
        Write-Host "快照校验完成：$($manifest.source_file_count) 份 CSV，$($manifest.first_csv) 至 $($manifest.last_csv)。"
    } finally { $client.Dispose() }
}

function Test-ReviewReadiness([string]$Review, [string]$Data, [string]$Youlong) {
    $missing = @()
    $config = $null
    $requiredFiles = @('立即复盘.cmd', 'run_review.ps1', 'config.json', 'skills/FROZEN.json',
        'pipeline/run.py', 'pipeline/common.py', 'pipeline/pull_today.py', 'pipeline/review_day.py',
        'pipeline/render.py', 'pipeline/verify_data.py')
    foreach ($name in $requiredFiles) {
        if (!(Test-Path -LiteralPath (Join-Path $Review $name) -PathType Leaf)) { $missing += (Join-Path $Review $name) }
    }
    $configPath = Join-Path $Review 'config.json'
    if (Test-Path -LiteralPath $configPath -PathType Leaf) {
        $config = Get-Content -LiteralPath $configPath -Encoding UTF8 -Raw | ConvertFrom-Json
        foreach ($key in @('data_dir', 'python', 'downloader', 'downloader_cwd', 'data_deadline', 'retry_minutes')) {
            if ([string]::IsNullOrWhiteSpace([string]($config.$key))) { $missing += "config.json 缺少配置：$key" }
        }
        if ($config.data_dir -ne $Data) { $missing += "config.json 的 data_dir 应与冻结引擎的数据路径一致：$Data" }
    }
    $freezePath = Join-Path $Review 'skills/FROZEN.json'
    if (Test-Path -LiteralPath $freezePath -PathType Leaf) {
        $frozen = Get-Content -LiteralPath $freezePath -Encoding UTF8 -Raw | ConvertFrom-Json
        if ($null -eq $frozen.files -or !@($frozen.files.PSObject.Properties).Count) {
            $missing += 'skills/FROZEN.json 缺少文件指纹。'
        }
        foreach ($entry in $frozen.files.PSObject.Properties) {
            $file = Join-Path (Join-Path $Review 'skills') $entry.Name
            if (!(Test-Path -LiteralPath $file -PathType Leaf) -or
                (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ne $entry.Value) {
                $missing += "冻结文件缺失或指纹不符：$($entry.Name)"
            }
        }
    }
    $downloader = Join-Path $Youlong 'scripts/tdx-daily-download.py'
    if ($config -and $config.downloader) { $downloader = $config.downloader }
    if (!(Test-Path -LiteralPath $downloader -PathType Leaf)) { $missing += $downloader }
    $cwd = $Youlong
    if ($config -and $config.downloader_cwd) { $cwd = $config.downloader_cwd }
    if (!(Test-Path -LiteralPath $cwd -PathType Container)) { $missing += "下载器工作目录：$cwd" }
    $universe = Join-Path $Youlong '.catdesk-output/pit-cache-data20/universe.json'
    if (!(Test-Path -LiteralPath $universe -PathType Leaf)) { $missing += $universe }
    $daily = Join-Path $Youlong '.catdesk-output/pit-cache-data24-t0ev035/_daily-raw'
    $dailyCache = Join-Path $Review 'skills/stock-roundtable/cache/daily_raw.parquet'
    if (!(Test-Path -LiteralPath $dailyCache -PathType Leaf) -and
        !(Get-ChildItem -LiteralPath $daily -File -Filter '*.json' -ErrorAction SilentlyContinue | Select-Object -First 1)) {
        $missing += "历史日线目录 $daily，或缓存文件 $dailyCache"
    }
    $latest = Get-ChildItem -LiteralPath $Data -File -Filter '*.csv' -ErrorAction SilentlyContinue |
        Where-Object Name -match '^\d{4}-\d{2}-\d{2}\.csv$' | Sort-Object Name -Descending | Select-Object -First 1
    if ($latest) { Write-Host "本地分钟行情最新日期：$($latest.BaseName)" }
    else { $missing += "分钟行情：$Data\YYYY-MM-DD.csv" }

    $python = $null
    if ($config -and $config.python -and (Test-Path -LiteralPath $config.python -PathType Leaf)) {
        $python = $config.python
    } else {
        $command = Get-Command python.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($command -and $command.Source -notlike '*\WindowsApps\python.exe') { $python = $command.Source }
    }
    if (!$python) {
        $missing += '64 位 Python（原机 3.10.11）。安装后配置 PATH 或 config.json 的 python。'
    } else {
        Write-Host "复盘使用的 Python：$python"
        $version = & $python -B -c 'import sys, struct; print(sys.version.split()[0]); sys.exit(0 if sys.version_info >= (3,10) and struct.calcsize(''P'') == 8 else 1)'
        if ($LASTEXITCODE -ne 0) { $missing += "需要可用的 64 位 Python 3.10 或更新版本：$python" }
        else {
            Write-Host "Python 版本：$version"
            $probe = @'
import importlib
import sys

for name in sys.argv[1:]:
    try:
        importlib.import_module(name)
    except Exception:
        print(name)
'@
            $modules = @($ReviewPackages.Keys)
            $failed = @(& $python -B -c $probe @modules)
            if ($LASTEXITCODE -ne 0) { $missing += 'Python 依赖检测进程异常退出。' }
            foreach ($module in $modules) {
                if ($failed -contains $module) { $missing += "Python 模块无法导入：$module" }
            }
        }
    }
    if (@($missing | Where-Object { $_ -like '*Python*' }).Count) {
        $deps = ($ReviewPackages.Keys | ForEach-Object { "$_==$($ReviewPackages[$_])" }) -join ' '
        Write-Host "原机依赖安装命令：python -m pip install $deps"
    }
    if ($missing.Count) {
        Write-Host '运行「立即复盘」还需处理：'
        foreach ($item in $missing) { Write-Host "  - $item" }
    } else {
        Write-Host "本机文件与 Python 导入检查通过。入口：$(Join-Path $Review '立即复盘.cmd')"
    }
    Write-Host '完整复盘还需连接通达信行情服务器，并补齐快照之后缺失的历史交易日。'
    return !$missing.Count
}

function Invoke-ReviewRestore([string]$Root, [string]$Tag, [switch]$OnlyCheck) {
    $resolved = (Resolve-Path -LiteralPath $Root).ProviderPath
    Assert-PlainItem $resolved -Directory
    $review = Join-Path $resolved 'review'
    $data = Join-Path $resolved 'data'
    $youlong = Join-Path $resolved 'youlong'
    if (!$OnlyCheck) {
        $git = Get-Command git.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (!$git) { throw '缺少 Git for Windows。安装后再次运行恢复脚本。' }
        Sync-ReviewCode $git.Source $review
        if (Test-Path -LiteralPath $data) { Assert-PlainItem $data -Directory }
        Restore-MinuteData $git.Source $resolved $data $Tag
    }
    return Test-ReviewReadiness $review $data $youlong
}

if ($MyInvocation.InvocationName -ne '.') {
    try {
        if (!(Test-Path -LiteralPath 'D:\' -PathType Container)) {
            throw '新电脑需要有 D: 盘，冻结引擎和下载器使用固定的 D: 路径。'
        }
        if (!(Invoke-ReviewRestore 'D:\' $Snapshot -OnlyCheck:$CheckOnly)) { exit 2 }
    } catch {
        Write-Warning $_.Exception.Message
        if (!$CheckOnly -and (Test-Path -LiteralPath 'D:\')) {
            try { Test-ReviewReadiness 'D:\review' 'D:\data' 'D:\youlong' | Out-Null }
            catch { Write-Warning "依赖检查失败：$($_.Exception.Message)" }
        }
        exit 1
    }
}
