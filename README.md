# CF Switcher

English · [简体中文](README.zh-CN.md)

CF Switcher is a macOS menu bar app for switching between Cloudflare logins. Keep one login active for the Cloudflare CLI (`cf`) and a separate certificate active for `cloudflared`. A checkmark shows the current selection in each tab.

## Requirements

- macOS 14 Sonoma or later
- Xcode 16 or later with Swift 6 to build the app
- The command-line tool for each tab you use

| Tab | Install | Manages |
| --- | --- | --- |
| CF | `npm install --global cf` | The default Cloudflare CLI profile |
| Cloudflared | `brew install cloudflared` | The account certificate for managing tunnels |

## Installation

Download the macOS universal ZIP from [GitHub Releases](https://github.com/joltzeal/cf-switcher/releases/latest). Extract it and drag `CFSwitcher.app` to **Applications**. The same app runs on Apple silicon and Intel Macs.

Open CF Switcher and look for the cloud in the menu bar. The app uses a Chinese interface. Release builds use an ad hoc signature and have no Apple notarization.

### Build from source

Download and extract the source, then run this command from the project folder.

```sh
./scripts/build-app.sh
```

In Finder, drag `dist/CFSwitcher.app` to **Applications** and open it.

## Switch accounts

1. Click the cloud and choose **CF** or **Cloudflared**.
2. Select **导入本机当前登录** to save an existing login, or **添加账号** to sign in through your browser. With saved accounts, the import button reads **导入当前**.
3. Click an account to activate it. The next CLI command that uses the default credential will pick it up.
4. Open **…** beside an account to rename it (**重命名**), sign in again (**重新登录**), or remove it (**删除**). Removing the active account also removes its managed link.

Use the gear menu to show the account name in the menu bar (**状态栏显示账号名**) or open the data folder (**打开配置目录**).

### Launch at login

Open the installed app and choose **⚙ → 开机自启**. If the menu shows **待批准**, select **在系统设置中批准登录项…** and allow CF Switcher in macOS Login Items. Use the same toggle to turn automatic launch off.

## Credentials and privacy

CF Switcher points each CLI's default credential path at the selected local file using a symbolic link.

| Tool | Default path on macOS |
| --- | --- |
| CF | `~/Library/Preferences/cloudflare/config/default.json` or `default.enc` |
| Cloudflared | `~/.cloudflared/cert.pem` |

The app stores account metadata, credentials, and backups in `~/.config/cf-switcher/`. It creates private directories (`0700`) and files (`0600`). Treat this folder as sensitive. Plain JSON and PEM files can contain reusable tokens. Keyring-backed profiles stay encrypted and may need a name such as “Work” or “Personal” to distinguish them.

For readable credentials, CF Switcher queries the Cloudflare API to identify users, accounts, and zones. If it cannot identify a new login, you can import it as a separate entry.

## Troubleshooting

- **The CLI uses another login.** Check for `CLOUDFLARE_API_TOKEN`, an explicitly selected profile, or a custom certificate path. If you use `XDG_CONFIG_HOME`, make sure the app and terminal see the same value.
- **The storage mode changed.** Use **… → 重新登录** to save a fresh login in the CLI's current storage format.
- **An account is missing.** Click the refresh icon. If the app reports a configuration error, check `config.json` in the data folder before making changes.
