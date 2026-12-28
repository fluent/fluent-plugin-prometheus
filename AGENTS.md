# Guidance for coding agents

This file is for AI coding agents (Claude Code, Cursor, Codex, Copilot, ...) working in this repository. Humans should read README.md.

## Repository layout

- `lib/fluent/plugin/in_prometheus.rb` - the `prometheus` input, which serves `/metrics` and `/aggregated_metrics`. It uses the `http_server` plugin helper, or WEBrick directly (`start_webrick`) for `<ssl>` with `extra_conf` and for some IPv6 addresses. When you change one path or one endpoint, check if the others have the same problem.
- `lib/fluent/plugin/in_prometheus/async_wrapper.rb` - sends the requests to the other workers for `/aggregated_metrics` when the `http_server` helper is used and the `async-http` gem is installed. Otherwise, including always with WEBrick, `do_request` in `in_prometheus.rb` sends them.
- `lib/fluent/plugin/prometheus_metrics.rb` - merges the metrics of all workers for `/aggregated_metrics`
- `lib/fluent/plugin/in_prometheus_monitor.rb`, `in_prometheus_output_monitor.rb` and `in_prometheus_tail_monitor.rb` - the inputs that export the internal metrics of Fluentd
- `lib/fluent/plugin/filter_prometheus.rb` and `out_prometheus.rb` - the `prometheus` filter and output. Both use `lib/fluent/plugin/prometheus.rb` for `<metric>`, `<labels>` and `<initlabels>`, so a change there affects both.
- `spec/` - tests written with RSpec
- `README.md` - user documentation

All plugins share one registry, `Prometheus::Client.registry`. It stays when Fluentd reloads its configuration without a restart, so a new plugin instance finds the metrics and values of the old one.

## Developing

- Install: `bundle install`
- Run all specs: `bundle exec rake spec`. This takes a few seconds and needs no Prometheus server.
- Run one file: `bundle exec rspec spec/fluent/plugin/in_prometheus_spec.rb`. Add `-e 'text'` to run only the matching examples.
- The IPv6 examples are skipped on a machine without IPv6. Say so in the pull request if your change affects IPv6.
- Do not invent parameters. Check the `config_param` and `config_section` declarations under `lib/`. If the README differs from the code, follow the code and report the difference.

## Conventions

- Every commit needs a DCO sign-off (`git commit -s`).
- Keep each pull request focused on one problem or feature. Do not add unrelated log messages, refactoring or reformatting.
- Keep existing configurations working as before. This includes metric names, metric types, label values and HTTP response headers. If a change in their behavior is unavoidable, explain it in the pull request.
- The gemspec allows old versions of `fluentd` and `prometheus-client`, but CI tests only the latest ones. Before you use a newer API, check that the allowed versions have it. The `async-http` gem can be missing, or be an old version that uses `async-io`.
- Do not write private keys or other secrets to logs or HTTP responses. Error messages can contain them.
- Add or update specs for behavior changes. A new spec must fail without your change. Give it a timeout if it can hang.
- Update `README.md` when you add a parameter or change what users see.
- Do not change `ChangeLog` or the version in the gemspec. They are updated at release time.

## Issues and pull requests

- Report a bug only after you reproduce it. Include a minimal configuration, the steps and the actual output. Remove passwords and other secrets from them.
- Blank issues are disabled. Use `.github/ISSUE_TEMPLATE/bug_report.yaml` or `.github/ISSUE_TEMPLATE/feature_request.yaml` and answer every required field.
- `gh issue create --body` skips these forms. Write the field names of the form as headings in the body, for example `### Describe the bug` and `### To Reproduce`.
- Questions belong in [Discussions](https://github.com/fluent/fluentd/discussions), not in issues.
- In a pull request, explain why the change is needed and how it solves the problem. Describe only what the final diff does.
