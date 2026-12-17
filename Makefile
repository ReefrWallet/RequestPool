# Release mode: the tests simulate hours of traffic.
TEST := swift test -c release -Xswiftc -enable-testing

.PHONY: benchmark format lint release test

benchmark:
	swift run -c release SchedulerBenchmark

format:
	mise x swiftformat -- swiftformat .

lint:
	mise x swiftformat -- swiftformat . --lint
	mise x swiftlint -- swiftlint lint --strict --quiet

# `make release VERSION=x.y.z` is a dry run; add PUBLISH=1 to tag, push and
# publish the GitHub release (see Scripts/release.sh).
release:
	@test -n "$(VERSION)" || { echo "usage: make release VERSION=x.y.z [PUBLISH=1]"; exit 64; }
	@PUBLISH="$(PUBLISH)" Scripts/release.sh $(VERSION)

test:
	$(TEST)
