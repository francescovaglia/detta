PROJECT := Detta.xcodeproj
SCHEME  := Detta
DERIVED := DerivedData

.PHONY: build release run check clean

build:
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration Debug -derivedDataPath $(DERIVED) build

release:
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration Release -derivedDataPath $(DERIVED) build

run: build
	-killall Detta 2>/dev/null || true
	open $(DERIVED)/Build/Products/Debug/Detta.app

# Pure-logic self-check: WAV header, per-app prompt routing, Scribe prompt order. No test target, no framework.
check:
	@mkdir -p $(DERIVED)
	swiftc -O -o $(DERIVED)/selfcheck \
		Detta/Audio/WAV.swift \
		Detta/Audio/LiveScribe.swift \
		Detta/AppSupport.swift \
		Detta/Context/StyleRules.swift \
		Detta/Context/FocusContext.swift \
		Detta/Context/Vocabulary.swift \
		Detta/Context/CorrectionLearner.swift \
		Detta/Context/SpokenNumbers.swift \
		Detta/Groq/GroqClient.swift \
		Detta/Input/Shortcut.swift \
		Tests/main.swift
	./$(DERIVED)/selfcheck

clean:
	rm -rf $(DERIVED)
