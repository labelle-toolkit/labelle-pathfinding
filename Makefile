# Labelle Pathfinding - Makefile
#
# Available targets:
#   make test         - Run unit tests
#   make spec         - Run zspec tests
#   make clean        - Clean build artifacts
#   make help         - Show this help message

.PHONY: all test spec clean help

# Default target
all: test spec

# Run unit tests
test:
	@zig build test

# Run zspec tests
spec:
	@zig build spec

# Clean build artifacts
clean:
	@rm -rf zig-out .zig-cache
	@echo "Build artifacts cleaned."

# Help
help:
	@echo "Labelle Pathfinding"
	@echo ""
	@echo "Testing:"
	@echo "  make test      - Run unit tests"
	@echo "  make spec      - Run zspec tests"
	@echo "  make all       - Run all tests (default)"
	@echo ""
	@echo "Other:"
	@echo "  make clean     - Clean build artifacts"
	@echo "  make help      - Show this help message"
