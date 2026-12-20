# @agoodway/goodbase-theme

The framework-independent runtime stores the preference as `system`, `light`
or `dark` under `goodbase:theme` by default. Configure the key before
initializing or mounting a theme toggle.

```ts
import { initTheme, setThemeStorageKey } from "@agoodway/goodbase-theme"

setThemeStorageKey("product:theme")
const dispose = initTheme()
```

Call `dispose()` on teardown. Initialization sets the document's
`data-theme-preference` and resolved `data-theme`, and keeps them current
across tabs and system appearance changes. It leaves storage untouched.

`getTheme()` reads the preference. `setTheme("dark")` applies and persists
it, returning the resolved appearance. The original names
`getThemePreference` and `applyThemePreference` remain available.

`subscribeTheme(listener)` returns an unsubscribe function. The listener
receives the preference, including `system` on system appearance changes.
Call `resolveTheme(preference)` for the current light or dark appearance.
All four functions for reading, setting, initializing, and subscribing accept
a final `{ storageKey }` option to override the default for that call.
