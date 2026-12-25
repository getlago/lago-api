# Canaries

Each scenario here is built to fail. It asserts something false, so that its
failure proves one assertion mechanism of the runner still asserts. The
`canary:` key of a scenario names the mechanism (`guards`) and a text of the
expected failure (`fails_with`). A canary passes when the scenario fails with
that text. It fails the run in two cases:

- the scenario passes: "Canary passed: <guards> no longer asserts anything";
- the scenario fails for another reason: "Canary failed for another reason
  than <fails_with>".

The format is documented in spec/scenarios/README.md, and the canary mechanism
in gems/scenarist/README.md. The library has its own canaries for what it
ships (gems/scenarist/spec/sample/scenarios/canaries): the ones here run on
the Lago configuration, with the Lago steps. Add a canary when the
runner gets a new way to assert: one per mechanism, as small as possible, and
built so that the asserted failure is the only one.
