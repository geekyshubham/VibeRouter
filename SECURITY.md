# Security

## Report a problem

Please report security problems privately, not in a public issue:

1. Open [the Security tab](https://github.com/Geekyshubham/VibeRouter/security) and click **Report a vulnerability**.
2. Say which version you use, what can go wrong, and how to see it happen.

Leave out real tokens, keys and login files. If a login may have leaked, sign out of that account at the provider first.

If the button is missing, open an issue that says only that you have a security report. Do not describe the problem there.

This is a small open source project without a paid security team or a bug bounty. There is no promised response time.

## Versions that get fixes

Only the [latest release](https://github.com/Geekyshubham/VibeRouter/releases/latest) gets security fixes. Versions before 1.5.0 have known security problems, so please update.

## What VibeRouter protects, and what it does not

- The proxy and its console accept connections only from your own Mac, refuse requests from websites, and ask for a key that is made on your Mac.
- Saved logins are files that only your Mac user can read. A program that runs as you can read them too. VibeRouter cannot protect you from malware on your Mac.
- Someone with the key in `~/.cli-proxy-api/local-api-key.txt` can use your plans from your Mac.

## Check a download

Every release from 1.5.0 is signed and notarised, and GitHub records which commit and workflow built it. With the [GitHub command line tool](https://cli.github.com):

```bash
gh attestation verify VibeRouter-arm64.dmg --repo Geekyshubham/VibeRouter
```
