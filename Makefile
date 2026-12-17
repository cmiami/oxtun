.PHONY: bootstrap project build test release-unsigned release clean

CARGO_PATH = PATH="$$HOME/.cargo/bin:$$PATH"

# Fetches the pinned XcodeGen and generates Oxtun.xcodeproj from project.yml.
bootstrap project:
	Scripts/bootstrap.sh

# Compiles and links the Debug app, unsigned: needs no Apple account. CI runs the same.
# A signed Debug build is Xcode's Run, or docs/BUILDING.md, "Signed Debug build".
build: project
	xcodebuild -project Oxtun.xcodeproj -scheme Oxtun -configuration Debug -derivedDataPath build/DerivedData build CODE_SIGNING_ALLOWED=NO

# Every unit test: the Swift packages and the Rust engine. CI runs the same.
test:
	swift test --package-path Packages/OxtunKit
	swift test --package-path CLI
	swift test --package-path App
	swift test --package-path Extension
	cd engine && $(CARGO_PATH) cargo test --locked

# The whole release pipeline without credentials; output in build/unsigned/.
release-unsigned:
	Scripts/release.sh --unsigned

# The signed, notarized release into dist/. Arguments: make release ARGS="--notary-profile <profile>".
release:
	Scripts/release.sh $(ARGS)

clean:
	rm -rf build dist Oxtun.xcodeproj
	cd engine && $(CARGO_PATH) cargo clean
