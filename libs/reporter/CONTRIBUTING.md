# Contributing

Thanks for helping. heals-reporter is licensed under the [Apache License 2.0](LICENSE),
and contributions are accepted under the same licence.

## Sign your commits (DCO)

Every commit needs a `Signed-off-by` line, certifying the
[Developer Certificate of Origin](https://developercertificate.org/): that you
wrote the change, or have the right to submit it under this licence.

```
git commit -s
```

## Before you open a pull request

- `mise install`, then `mix format --check-formatted` and `mix test` must pass.
- Keep the strip step (`Reporter.Strip`) in front of every sink. A change that
  lets identifiers reach an external sink needs a test that shows it is removed.

## Security issues

Don't open a public issue. Email contact@heals.dev with the subject
"Security report"; see https://heals.dev/security.html.
