# Portable app workflow

Use one index.html with viewport metadata, a linked stylesheet and a script type=module. Keep URLs relative, include explicit extensions, and avoid build-time aliases. A small app can be entirely self-contained and offline. Browser modules can require HTTP serving; opening a file directly is not always equivalent.

Suggested checks on a host: node --check apps/<id>/app.js for syntax, project-specific tests for calculations/state transitions, and a browser for keyboard/touch/layout behavior. Use existing test infrastructure when present. Commands depend on node being installed; runtime_info reports availability. Python's http.server can serve a preview, but run and secure a persistent preview separately from a single bounded tool request.

State handling: save as the user acts, catch quota/JSON errors, validate parsed types, and migrate older state without discarding it. Do not use a model request to store routine app state. Network requests require the target's CORS policy to permit the preview origin.

Accessibility: semantic buttons and labels, visible focus, meaningful input types, reduced-motion preference, screen-reader status for asynchronous actions. A phone-sized layout should remain usable at larger text sizes.

A delivered source folder is not an installed iOS app. The user may export files, publish through an explicitly requested GitHub operation or deploy on their chosen host. Harness does not automatically deploy or install the result.
