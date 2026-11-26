# 淘汰的 skill

2026-11-15 用户要求：skill 要和本人在网上公开的战法或策略一致，找不到真实证据支撑的就淘汰；随后又要求拿掉瑞鹤仙。
核对见 `D:\review\skills_candidates\_verify\report.md`。

| skill | 淘汰原因 |
|---|---|
| 章盟主（`zhang-mengzhu`） | 本人没有公开讲过交易方法（《中国经济周刊》2018：“他的公开言论很少，也没有直接接受过媒体的采访”）。skill 写的是从龙虎榜、股东名单、监管文书推出来的“大资金趋势”风格，skill 自己也声明“不代表章建平本人的交易方法”。 |
| 方新侠（`fang-xinxia`） | 本人没有公开讲过交易方法，身份也没有经过主流媒体披露；网传“心法语录”没有原帖。skill 写的是媒体报道的龙虎榜足迹归纳出的“容量趋势”风格。 |
| 瑞鹤仙（`ruihexian`） | 本人讲过方法，skill 已按原帖更正（这里存的是更正后的版本）。但他靠业绩、公告、估值找预期差，“鄙视炒消息、抢帽子这种裸炒”；回测只有行情数据，引擎里的瑞鹤仙只能按板块涨停和放量选票，测的不是他的方法。用户 2026-11-15 决定拿掉。 |

- 三个文件夹原样移到这里（瑞鹤仙的 SKILL.md 是更正后的版本）。引擎 `stock-roundtable\engine\debaters.py` 的 `all_debaters()`
  去掉了这三位（类定义还在，不再使用）。圆桌从九位变成六位：炒股养家、92科比、陈小群、赵老哥、作手新一、乔帮主。
  最优组合的五位成员和它们的 skill 没有动；每位辩手各自选票，五位的第一选择不受影响。
- `D:\review\skills\`（冻结副本，`skills_retired\`）和 `D:\skills\stock\`（源目录，`_retired\`）同一天同样改过；
  `D:\review\skills\FROZEN.json` 去掉了三位的 SKILL.md 并重新取了指纹。以后用 `pipeline\freeze.py --force` 从源目录重新冻结，拿到的也是六位。
- 改之前的文件备份在 `D:\review\.backup\2026-11-15-before-retire\`（第一步）和 `D:\review\.backup\2026-11-15-before-ruihexian\`（第二步）。
