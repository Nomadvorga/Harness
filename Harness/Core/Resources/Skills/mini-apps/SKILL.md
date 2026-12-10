# Small portable web apps

Harness adaptation of Fish Pocket's mini-app category. Harness has no Mini Apps gallery, fishapp:// handler, bundled React compiler, home-screen installer or Pocket checker. Loading this skill adds instructions only. Read references/web-apps.md for a practical portable workflow.

Create a simple web app as ordinary workspace files, usually apps/<id>/index.html, style.css and app.js. Prefer vanilla HTML/CSS/JavaScript with relative imports so it needs no bundler. Do not write App.jsx while claiming Harness will compile it. React or other dependencies require an explicit host build setup and actual verification.

Inspect an existing app before changing it. Preserve stored user data. Use localStorage or IndexedDB for small device-local state, handle invalid/old data defensively, and migrate schemas when needed. Never embed provider keys, PATs or runtime tokens into a front end.

Design for 375–430px portrait screens, touch targets >=44px, system fonts, dark-mode media queries, readable contrast, safe-area padding for fixed bottom controls and dynamic viewport units. Avoid hover-only interactions and keyboard-obscured controls. Use the user's language.

Write source with native file tools. If a runtime is connected, push each text file, then use host tools for syntax/tests/preview. A preview server on the host is reachable only through its actual network/tunnel URL; localhost on the phone does not reach the host. The command runtime has finite deadlines and is not a production hosting service. Do not start an indefinite server and promise persistent hosting.

Test important interactions with tools that are actually available. A Python HTTP response confirms serving, not visual quality. If no browser tool exists, provide exportable source and exact host run instructions while stating that touch/visual behavior was not checked. Deliver a real artifact or repository location, not a fictional Pocket app link.
