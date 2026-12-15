# Release mode: the tests simulate hours of traffic.
TEST := swift test -c release -Xswiftc -enable-testing

.PHONY: benchmark lint test

benchmark:
	swift run -c release SchedulerBenchmark

lint:
	mise x swiftlint@0.65.0 -- swiftlint lint --strict --quiet

test:
	$(TEST)
