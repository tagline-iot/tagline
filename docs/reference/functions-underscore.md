# tagline:underscore

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)
<!-- docs-nav:end -->

`tagline:underscore` is [Underscore.js](https://underscorejs.org) 1.13.8,
the collection and object helpers library, built into the functions runtime.
Import the `_` object, or single functions by name:

```js
import _, { groupBy, pick } from "tagline:underscore";

export function handler(event) {
    const byDevice = groupBy(event.readings, "device");
    const hottest = _.chain(event.readings).pluck("t").max().value();
    return { devices: _.keys(byDevice), hottest, meta: pick(event, "site", "at") };
}
```

The module is the library's own ES module build, vendored unchanged in
[functions/src/js/vendor/underscore](../../functions/src/js/vendor/underscore/README.md)
with its MIT license. Everything in the
[Underscore documentation](https://underscorejs.org) applies, with these
differences inside a function:

| Functions | Inside a function |
|---|---|
| `delay`, `defer`, `debounce`, `throttle` | Throw `ReferenceError`: the runtime has no timers |
| `template` | Works. Templates are compiled with `new Function`, so compile templates from your own code, never from request data |
| `random`, `shuffle`, `sample` | Use `Math.random`, which is not cryptographically secure; use `randomBytes` from [tagline:crypto](functions-crypto-and-secrets.md) for tokens |
| `mixin`, `templateSettings` | Change `_` for the current invocation only |

The module is compiled to bytecode when the runtime is built, so importing
it takes about 1 ms of the invocation's CPU time in a release build.
Functions that do not import it pay nothing.
