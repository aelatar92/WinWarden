# Third-party notices

WinWarden is an original implementation. No source files from other projects are included.
While designing it, the following MIT-licensed projects were studied, and some publicly documented facts were cross-checked
against them: registry value names and data, and the general approach of certain operations.
They are acknowledged here with thanks.

| Project | License | Referenced for |
|---|---|---|
| [Win11Debloat](https://github.com/Raphire/Win11Debloat) by Raphire | MIT | Registry values for Copilot/Recall/Click to Do, Edge/Chrome AI policies, Brave policies, Settings 365 ads, Windows Update UX values; the idea of a JSON registry backup before applying changes |
| [WinUtil](https://github.com/ChrisTitusTech/winutil) by Chris Titus Tech | MIT | Declarative JSON tweak catalog concept; Microsoft Edge system-level uninstall approach (temporary legacy stub + official uninstaller); DNS provider list; headless/config run mode |
| [Sophia Script for Windows](https://github.com/farag2/Sophia-Script-for-Windows) by Team Sophia | MIT | Pre-flight safety checks; restore point creation that lifts the 24-hour limit (`SystemRestorePointCreationFrequency`); mirroring policies into `Registry.pol` / gpt.ini so they show in gpedit.msc; Defender hardening options |

## Data used at run time (not distributed)

| Resource | License / terms | When it is used |
|---|---|---|
| [StevenBlack/hosts](https://github.com/StevenBlack/hosts) unified hosts list | MIT | Downloaded only when you press *Add ad/malware blocklist* in the Hosts editor and confirm |
| [api.ipify.org](https://www.ipify.org/) | Free public API | Only when you run the *Public IP lookup* tool |
| [winget](https://github.com/microsoft/winget-cli) packages | Each package's own license | Only when you choose programs to install or upgrade |

The MIT license text of each referenced project is available in its repository.
Windows, Microsoft Edge, Copilot, Office, Xbox and OneDrive are trademarks of Microsoft Corporation;
Firefox is a trademark of the Mozilla Foundation; Chrome is a trademark of Google LLC; Brave is a trademark of Brave Software, Inc.
WinWarden is not affiliated with or endorsed by any of them.
