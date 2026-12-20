## Deploy compatible FLAME callers and runners

Use one immutable release image for callers, pool hosts and runners. A native
anonymous function carries its captured values and a reference to compiled
code. The runner needs the matching build of the module that created the
function, plus compatible dependencies. Changing another function in that
module can invalidate the closure.

Before sending work after an upgrade or rollback:

1. Pause submissions and drain outstanding work, including casts and placed children.
2. Replace the pool hosts and retire old runners. Compare the runner image
   digest with the release you plan to run on callers. `FLAME.FlyBackend`
   defaults to the host's `FLY_IMAGE_REF`. Check any `:image` override too.
   Changing the image for future boots does not update warm runners.
3. Deploy the matching callers. Run a harmless captured function through each
   pool before resuming traffic. One successful call checks only one runner.

Goodbase cannot check the executing module before dispatch. FLAME chooses a
runner during checkout and may need to boot it first. A host can forward a
function even when its own copy of the module differs. Checking the host would
reject that working case and miss a stale runner. With `FLAME.LocalBackend`,
the host itself executes the function.

An incompatible closure can terminate a call with `:badfun` before the body
runs. A cast can return `:ok` before execution fails. Treat these failures as
deployment problems. Do not replay work automatically: a nested function can
also fail after the outer function has already made changes.
