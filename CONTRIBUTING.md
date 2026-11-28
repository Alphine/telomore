# Contributing

Thanks for looking. Bug reports, reproductions of the experiments (including ones that disagree with ours), and small
pull requests are all welcome. This is a computational research prototype: no change may add a clinical, diagnostic or
anti-ageing claim ([`docs/SCIENTIFIC_SCOPE.md`](docs/SCIENTIFIC_SCOPE.md)).

## Set up

Python 3.11+ and Node 22. No GPU, no paid service.

```bash
pip install -e ".[dev]"
python -m pytest                              # backend and model
cd frontend && npm ci && npx vitest run       # web app
node --test "foci/tests/*.test.mjs"           # Foci Lab, no packages needed
```

Run the app with `uvicorn backend.main:app --reload --port 8000` and `npm run dev` in `frontend/`. Foci Lab is static:
`python -m http.server --directory foci/web`.

## Good places to start

- Rerun an experiment from [`docs/EXPERIMENT_PROTOCOL.md`](docs/EXPERIMENT_PROTOCOL.md) and report whether you get the
  same numbers.
- Check the foci counter against images you have counted by hand. It is **unvalidated**, and counts that disagree are
  useful.
- Items in [`docs/ROADMAP.md`](docs/ROADMAP.md), for example importing your own measurements and fitting parameters.

## Pull requests

- One topic per pull request, with a test for behaviour you change. CI must pass.
- If you change the model, optimiser or response shapes, rebuild the demo cache
  (`python scripts/build_demo_cache.py`) and commit the result.
- Numbers in documentation must come from a run you can reproduce; say which command produced them.
- Foci Lab's `lab.html` must stay unable to send data anywhere (`foci/tests/io-nonetwork.test.mjs`).
- Image data you add needs a licence that allows redistribution, stated next to the files.

## Licence

By contributing you agree that your work is released under the MIT licence of this repository.
