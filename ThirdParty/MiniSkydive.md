# MiniSkydive

This product includes code from [MiG-NJU/MiniSkydive, commit b7c2c19](https://github.com/MiG-NJU/MiniSkydive/tree/b7c2c19481b74910b5afabc13981b1d23b92ba17/app/Sources) under the [Apache License 2.0](MiniSkydiveKit/LICENSE).

- MiniSkydiveKit includes the original overlay, panel placement, shortcuts, native speech output and supporting types. HomeJarvis leaves the system input-source shortcut unregistered.
- The HomeJarvis companion, floating view, drag handle and view model adapt the native Mac client for Chinese controls, phone input, consent, settings and per-turn feedback.
- HomeJarvis keeps task processing inside the signed Mac app. It does not start the upstream Python server, a permanent microphone or a whole-desktop stream.
