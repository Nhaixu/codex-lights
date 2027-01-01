# 参与 Codex Lights

第一次参与？可以从补充一条使用说明、复现一个问题或改进一个测试开始。只想反馈问题或提出建议，直接到 [Issues](https://github.com/niutxhhh/codex-lights/issues) 搜索或新建即可。

> **保护日常使用的会话灯。** `build.sh` 会覆盖脚本同目录的 `Codex Lights.app`。请在独立开发目录构建，不要在存放日常 App 的目录试跑构建命令。

## 1. 选定需求

先看 Issue 的验收项、负责人和已有讨论，确认没有人正在做同一件事。如果没有合适的 Issue，先描述使用场景和期望结果。公开反馈前请隐去会话内容、账号和路径，切勿发布密钥、原始日志、数据库或漏洞细节。

有指派权限时，在 **Assignees** 中选择自己。没有权限也可以留言说明计划，例如：

> 我想补充贡献指南，重点说明如何在独立目录构建和验证。有人正在做这部分吗？

## 2. 从最新的 main 开始

下面以 [#1](https://github.com/niutxhhh/codex-lights/issues/1) 的贡献指南为例。实际操作时换成自己的需求编号和简短描述。先准备好 Git，在一个可写的工作目录里打开终端。以下两条路径任选一条。按顺序执行，任何命令报错都先停下来检查。

### 外部贡献者

在 [项目主页](https://github.com/niutxhhh/codex-lights) 点 **Fork**，在自己的账号下创建副本。将下面的 `YOUR_USERNAME` 换成你的 GitHub 用户名。已有本地副本时，检查 `git remote -v`，跳过已完成的步骤。

```sh
git clone https://github.com/YOUR_USERNAME/codex-lights.git &&
cd codex-lights &&
git remote add upstream https://github.com/niutxhhh/codex-lights.git
```

在克隆的仓库根目录检查远端地址。

```sh
git remote -v
```

确认 `origin` 指向你的 Fork、`upstream` 指向原项目后，再从原项目的最新主干创建需求分支。新克隆的目录本身就可以用于开发。

```sh
git fetch upstream &&
git switch --no-track -c docs/1-contributing upstream/main
```

### 有原仓库写权限的协作者

如果已克隆原仓库，在仓库根目录确认 `origin` 指向 `niutxhhh/codex-lights`。可以用 Git worktree 为需求建立独立目录，原目录保持原来的分支。先确认示例中的分支名和同级目录都未被占用。

```sh
git remote -v
```

确认远端地址正确后，再创建工作目录。

```sh
git fetch origin &&
git worktree add --no-track -b docs/1-contributing ../codex-lights-issue-1 origin/main &&
cd ../codex-lights-issue-1
```

**两条路径都要检查**：运行 `git rev-parse --show-toplevel` 和 `git status -sb`。确认当前目录是新开发目录，分支是自己的需求分支。若创建或切换失败，先检查 `git worktree list`，不要继续构建或强制覆盖已有工作。

## 3. 按改动类型验证

| 改动 | 建议检查 |
| --- | --- |
| 文档、GitHub 模板 | 预览排版，逐个打开链接，核对字段和示例。只改文档可跳过 Swift 构建。需要合入后才能检查的页面，在 PR 里标明。 |
| 会话、额度或历史逻辑 | 在 `tests/` 补充能复现问题的模拟样本，区分读取失败和真实零值，再运行构建与测试。 |
| 菜单或浮窗 | 完成构建与测试，另记录实际操作、预期和观察结果。截图先遮住会话标题、正文、账号及路径。 |

### 提交模拟日志

需要随代码提交的模拟日志放在 `tests/fixtures/` 或其子目录，文件名以 `.sample.jsonl`、`.sample.jsonl.zst` 或 `.sample.log` 结尾，例如 `tests/fixtures/empty.sample.jsonl`。其他日志默认被 Git 忽略。只使用人工构造或已脱敏的数据，提交前检查文件内容。

如果读取逻辑要求特定文件名，让测试在 `.build/mock data/` 下生成或重命名副本，保留仓库中样本的原名。数据库也在测试时生成，无需提交。

### 构建与测试 Swift 改动

准备 macOS 14 或更新版本、Swift 命令行工具和与目标架构兼容的 Zstandard 静态库。用 `swiftc --version` 检查工具链。缺少命令行工具时可运行 `xcode-select --install`。使用 Homebrew 时可用 `brew install zstd` 安装依赖。自备依赖时将 `ZSTD_PREFIX` 指向含 `include/`、`lib/libzstd.a` 和 `LICENSE` 的目录。

在新开发目录根部，按 [README 的本地构建和测试](README.md#本地构建和测试) 中的「开发和测试」说明依次执行代码块，任一步报错就停下排查。

1. `zsh build.sh` 编译主程序和监听器，校验配置与签名。看到「已生成」表示构建完成。
2. `zsh scripts/test.sh` 会编译并运行测试，首次运行无需预先构建 App。检查各项 `PASS` 输出和最终退出码 0。
3. 测试使用当前目录下的 `.build/mock data`，无需复制个人会话或历史数据库。遇到头文件或链接错误，先检查 `ZSTD_PREFIX` 和静态库架构。

### 排查 CI 失败

在 PR 的 **Checks** 或 [Actions](https://github.com/niutxhhh/codex-lights/actions/workflows/ci.yml) 中找到最新提交的 **macOS Build & Test**。展开第一个失败步骤。环境或依赖错误先对比架构、Swift、Xcode 和 zstd 版本。构建失败时运行 `zsh build.sh`，测试失败时运行 `zsh scripts/test.sh`。在同一分支修复并推送，确认新一轮检查通过。PR 默认验证预合并结果，合入后 main 会独立执行一次。

独立目录只能隔离文件。开发版仍可能共享 macOS 偏好设置、监听器和真实的 Codex 数据。请勿给开发版注册自动跟随，也无需停用日常版监听器。需要体验界面时，优先使用有独立数据的 macOS 测试账号或测试机。没有隔离条件时，在 PR 里说明哪些交互尚未验证。

## 4. 提交并推送自己的分支

先检查分支和文件清单。下面只提交贡献指南，按实际改动替换文件名和提交说明。如果第二条命令显示了无关改动，请先停下核对。

```sh
git status -sb
git diff --cached
```

确认后，只暂存准备提交的文件，查看空白字符检查结果和完整差异。

```sh
git add -- CONTRIBUTING.md
git diff --cached --check
git diff --cached
```

确认暂存差异只包含本次改动，没有安装包、编译产物、个人数据或凭证。运行 `git remote -v` 和 `git status -sb` 复核目标。`HEAD` 在这里代表当前需求分支。外部贡献者推送到自己的 Fork，协作者推送到原仓库的同名分支。

```sh
git commit -m "docs: 补充首次贡献的开发与验证步骤" &&
git push -u origin HEAD
```

## 5. 提交 Pull Request

在原项目的 [Pull requests](https://github.com/niutxhhh/codex-lights/pulls) 选择 **New pull request**。来自 Fork 时选择 **compare across forks**。目标仓库和分支选 `niutxhhh/codex-lights` 的 `main`，来源选自己推送的需求分支。

按 [PR 模板](.github/pull_request_template.md) 填写改动、体验变化、验证结果、风险和回退方式。只交付贡献指南时写「关联 #1」，让其余验收项继续开放。只有合入默认分支即可结项时，才在正文写 `Closes #1`。请替换为实际编号。

创建前在比较页核对差异。创建后在 **Files changed** 复查文件范围。收到评审意见后，在同一分支修改、验证、提交并运行 `git push`，原 PR 会随之更新。合入后按约定复核尚待验证的项目，例如打开 New issue 检查表单，无需发布测试 Issue。
