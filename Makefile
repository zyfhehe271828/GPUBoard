PYTHON ?= python3
IOS_DESTINATION ?= platform=iOS Simulator,name=iPhone 17

.PHONY: help preview test test-collector test-mac test-ios build-mac

help:
	@echo "make preview         使用模拟数据预览网页（仅本机，自动选择端口）"
	@echo "make test            运行采集器和 Mac 提醒测试"
	@echo "make test-collector  单独运行 Python 测试"
	@echo "make test-ios        在 iPhone 模拟器运行 XCTest"
	@echo "make build-mac       构建 mac/build/显卡提醒.app"

preview:
	$(PYTHON) collector/preview.py

test: test-collector test-mac

test-collector:
	$(PYTHON) -m unittest discover -s collector/tests -v

test-mac:
	bash mac/test.sh

test-ios:
	xcodebuild -quiet -project ios/GPUBoard.xcodeproj -scheme GPUBoard \
		-configuration Debug -destination "$(IOS_DESTINATION)" \
		-derivedDataPath build/DerivedData -parallel-testing-enabled NO \
		CODE_SIGNING_ALLOWED=NO test

build-mac:
	bash mac/build.sh
