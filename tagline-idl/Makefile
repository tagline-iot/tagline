# tagline-idl: the Tagline API contract (ADR-0021). POSIX sh and awk only.

.PHONY: check
check:
	sh check/run_checks.sh check/check_idl.awk tagline check/negative_cases.txt \
	  docs/thrift-mapping.md reference/pigeon-openapi.yaml
