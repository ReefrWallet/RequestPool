# Release mode: the tests simulate hours of traffic.
TEST := swift test -c release -Xswiftc -enable-testing

.PHONY: benchmark format lint test

benchmark:
	swift run -c release SchedulerBenchmark

format:
	mise x swiftformat -- swiftformat .

lint:
	mise x swiftformat -- swiftformat . --lint
	mise x swiftlint -- swiftlint lint --strict --quiet

test:
	$(TEST)
