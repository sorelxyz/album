# Contributing

Bug reports are the most useful thing you can send. Say what you did, what Album said (the exact words), and the last line of
Settings, which has the version. Leave out keys, passwords and the addresses of your backup places.

Want to change something bigger? Open an issue first, so nobody works for nothing.

For code:

- Branch off `internal` and open the pull request against it. `main` is what people should use.
- Run `scripts/test.sh` and the app tests (the README has the command). New behaviour needs a test.
- Look at your change in light and dark, with the keyboard and with VoiceOver.
- Never test with a library that you care about. `ROLL_PREVIEW=1` starts the app with made-up photos.

By sending a change you agree that it can be used, changed, sold and passed on by the owner of this project under any license,
also in a paid version. You keep the copyright of what you wrote.
