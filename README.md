# GitHub 高星项目观察

采集公开、非 fork 仓库的星标和 fork 数量。比较两次快照，找出新增、跨星标档位、数据变动和本次快照中缺失的项目，导出 JSON 和 CSV。

## 离线样例

需要 PowerShell 7 和 Node.js 20 或更新版本。下面两个快照用虚构数据模拟 GitHub 返回字段，采集和比较都使用正式命令。

~~~powershell
pwsh -NoProfile -File scripts/collect-high-star-universe.ps1 -Fixture examples/previous.json -OutputDir out/previous
pwsh -NoProfile -File scripts/collect-high-star-universe.ps1 -Fixture examples/current.json -OutputDir out/current
node scripts/compare.mjs --previous out/previous/high_star_universe.json --current out/current/high_star_universe.json --output out/comparison
~~~

两次分别读取 3 个符合条件的仓库。比较结果有 4 个变动，其中项目新增、跨档和本次缺失各 1 个。结果位于 `out/comparison/high_star_deltas.csv`、`high_star_deltas.json` 和 `delta_summary.json`。

## 采集公开仓库

安装 GitHub CLI，使用 `gh auth login --hostname github.com` 认证。命令使用 GitHub CLI 自己的认证配置。

~~~powershell
pwsh -NoProfile -File scripts/collect-high-star-universe.ps1 -OutputDir out/current -MinStars 10000
~~~

采集器按星标范围拆分查询，以应对每次 GitHub Search 查询的 1000 条上限。结果包括 `high_star_universe.json`、`query_manifest.json` 和 `summary.json`。GitHub 搜索结果会变化；比较前检查各次 `summary.json` 的 `baseline_complete` 并使用相同范围。本次缺失也可能是项目低于采集阈值。跨档按 1 万、5 万和 10 万星计算。
