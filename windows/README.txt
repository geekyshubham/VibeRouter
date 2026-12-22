VibeRouter for Windows

This is a small version you build yourself: the local proxy and its
management console. It has no usage panel. It is not signed, so Windows
warns before it opens, and it does not update itself.

Double-click VibeRouter.exe. It stays on the taskbar and starts the proxy.
Close the window, or choose Quit, to stop it.

Console:                  http://127.0.0.1:8318/management.html
Address for your tools:   http://127.0.0.1:8318/v1

Accounts are kept in %USERPROFILE%\.cli-proxy-api
The first launch copies config.yaml there. Change that copy, not the one
next to the program.

The console asks for a management key. Click Copy key, or choose Copy
management key from the taskbar menu. Every PC has its own key, in
%USERPROFILE%\.cli-proxy-api\management-key.txt. To change it, edit that
file and start VibeRouter again.

Several providers do not allow their subscription logins to be used in
other tools, and they can suspend accounts for it. The README has links to
their rules:
https://github.com/Geekyshubham/VibeRouter#before-you-connect-an-account
