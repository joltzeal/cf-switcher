# CF Switcher

[English](README.md) · 简体中文

CF Switcher 是一款 macOS 菜单栏应用，用来切换 Cloudflare 登录账号。你可以为 Cloudflare CLI（`cf`）和 `cloudflared` 分别选择账号。每个标签页里的勾选标记表示当前使用的账号。

## 系统要求

- macOS 14 Sonoma 或更高版本
- 构建应用需要 Xcode 16 或更高版本，包含 Swift 6
- 按需安装对应标签页使用的命令行工具

| 标签页 | 安装命令 | 管理对象 |
| --- | --- | --- |
| CF | `npm install --global cf` | Cloudflare CLI 的默认登录配置 |
| Cloudflared | `brew install cloudflared` | 用于管理隧道的账号证书 |

## 安装

从 [GitHub Releases](https://github.com/joltzeal/cf-switcher/releases/latest) 下载 macOS 通用版 ZIP，解压后将 `CFSwitcher.app` 拖到「应用程序」文件夹。该版本同时支持 Apple 芯片和 Intel Mac。

打开应用后，菜单栏会出现云朵图标。发布包采用本地临时签名，尚未经过 Apple 公证。

### 从源码构建

下载并解压源码，在项目根目录运行以下命令。

```sh
./scripts/build-app.sh
```

在访达中将 `dist/CFSwitcher.app` 拖到「应用程序」文件夹并打开。

## 切换账号

1. 点击菜单栏的云朵图标，选择 **CF** 或 **Cloudflared**。
2. 选择 **导入本机当前登录** 保存已有登录，或点击 **添加账号** 在浏览器中完成授权。列表中已有账号时，导入按钮显示为 **导入当前**。
3. 点击账号即可切换。下一次使用默认凭证的 CLI 命令会使用所选账号。
4. 点击账号旁的 **…** 可重命名、重新登录或删除账号。删除当前账号时，应用会一并移除指向该账号的软链接。

点击齿轮菜单，可开启 **状态栏显示账号名**，也可通过 **打开配置目录** 查看本地数据。

### 开机自启

从「应用程序」启动 CF Switcher，选择 **⚙ → 开机自启**。如果菜单显示 **待批准**，点击 **在系统设置中批准登录项…**，在 macOS 的登录项中允许 CF Switcher。此后每次登录 macOS 时，应用会自动启动。再次点击开关即可关闭。

## 凭证与隐私

CF Switcher 使用软链接将各工具的默认凭证路径指向选中的本地文件。

| 工具 | macOS 默认路径 |
| --- | --- |
| CF | `~/Library/Preferences/cloudflare/config/default.json` 或同目录下的 `default.enc` |
| Cloudflared | `~/.cloudflared/cert.pem` |

账号信息、凭证和备份保存在 `~/.config/cf-switcher/`。应用创建目录时设置权限为 `0700`，文件权限为 `0600`。明文 JSON 和 PEM 文件可能包含可用的令牌，请妥善保管该目录。使用钥匙串的凭证会保留加密格式，你可以将账号重命名为「工作」或「个人」以便区分。

对于可读取的凭证，应用会调用 Cloudflare API 查询用户、账号和域名信息。无法识别新登录身份时，可以将其单独导入。

## 常见问题

- **命令行仍在使用其他账号**。检查是否设置了 `CLOUDFLARE_API_TOKEN`、指定了其他登录配置或自定义证书路径。若使用 `XDG_CONFIG_HOME`，请确保应用与终端读取到的值一致。
- **凭证存储方式已变更**。选择 **… → 重新登录**，按照 CLI 当前的存储格式保存新凭证。
- **列表中缺少账号**。点击刷新图标。若应用提示配置异常，请先检查配置目录中的 `config.json`。
