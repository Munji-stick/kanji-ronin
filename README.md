# Kanji Ronin 漢字浪人

A Japanese travel phrasebook, lessons, quizzes and an adventure mode, installable on Android as a home-screen app.

**Install:** open the GitHub Pages link in Chrome on Android, tap ⋮ → *Add to Home screen* (or *Install app*). Works offline after the first load.

**iPhone:** open the link in Safari, tap Share → *Add to Home Screen*, then open it from there. Progress in Safari and in the Home Screen app is separate, so add it before you start.

`.github/workflows/ios.yml` builds the native iPhone app on a GitHub Mac (no Mac needed; run it by hand once a version is stable on Android), runs it in the iPhone simulator and posts screenshots to the `ios-build` prerelease. It is unsigned: TestFlight and the App Store need an Apple Developer account. `ios/smoke.js` drives the web app at iPhone size in Safari's engine.
