# PC Remote

Shut down your Windows PC, or put it to sleep, from your phone while you're already in bed. Now, on a timer, or asleep until a time you pick.

![The page on a phone: the PC is on, setting a timer, the timer running, and asleep](docs/phone.jpg)

A small program runs in the background on the PC and serves one page to your home Wi-Fi. There's no app to install, no account, and nothing goes through the internet.

## Install

1. Download this repo (Code, then Download ZIP) and unzip it.
2. Double-click **Install.bat** and accept the admin prompt.
3. Your browser opens a QR code. Scan it with your phone, then choose **Add to Home screen** in the phone's browser menu.

It starts with Windows from then on. **Uninstall.bat** removes it.

## Good to know

- You get 30 seconds to cancel, on the phone or on the PC.
- **Set a timer** shuts the PC down (or puts it to sleep) later. The timer runs on the PC, so you can put your phone away. A restart clears it.
- **Sleep until a time** wakes the PC by itself. The installer turns on "Allow wake timers" in Windows' power options for this. Not every PC can do it, so try it once.
- If a program has unsaved work, Windows waits for it. The phone tells you, and offers to shut down anyway.
- The link contains a random code, so other people on your Wi-Fi can't use it. The connection itself isn't encrypted, so only use it on a network you trust.
- The firewall only lets devices on the same network in.
- It can't wake the PC from the phone or turn it back on.
- **The link stopped working?** The router probably gave the PC a new address. Open **Show QR code.bat** and scan again. After waking up, the PC can need a minute or two to get back on the Wi-Fi, and the code appears once its address works. To keep one link for good, use the second link on that page: with [Tailscale](https://tailscale.com) on both the PC and the phone it never changes, and without it that's a `.local` link that some phones open.
- **The QR page says Windows refuses the address?** Windows thinks another device has it, usually because the router looks for the PC while Windows is still checking. Run **Fix the address.bat**. It does [what Microsoft suggests](https://learn.microsoft.com/troubleshoot/windows-server/networking/event-4199-windows-client-cannot-get-ip-address-dhcp-server): it turns that check off for the PC's network card. Windows turns it back on when the card restarts, so a small task does this again every time the Wi-Fi connects. Windows then no longer warns you if two devices really get the same address. **Uninstall.bat** turns the check back on.
- The log is in `%LOCALAPPDATA%\PCRemote\remote.log`.

Written in PowerShell, which every Windows PC already has. The page is plain HTML.
