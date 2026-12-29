# Experiments

Patches tried against the challenge and kept for reproduction. Neither is
Chrome's behaviour, and neither got topps.com past the click. Apply one with
`git apply`, build, and set its variable.

- `worker_digest_task.patch` (`LP_EXPERIMENT_WORKER_DIGEST_TASK=1`): in a
  worker, `crypto.subtle.digest` settles on a 0 ms task instead of a
  microtask, so workers that hash in a loop take turns with each other and
  with the page. topps66.
- `parallel_pow.patch` (`LP_EXPERIMENT_PARALLEL_POW=1`): a string a page
  posts to a worker that looks like the challenge's proof of work runs in a
  bare V8 isolate on a thread of its own, and its results come back as the
  worker's messages. Nine of them finish together, as Chrome's do. topps67.
