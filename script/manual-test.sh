#!/bin/bash
#
# Manual test script for stk
#
# Creates a temporary GitHub repo, makes test commits, and exercises stk commands.
# Requires: gh CLI authenticated, stk in PATH
#
set -e

REPO_NAME="stk-test-$(date +%s)"
REPO_DIR="/tmp/$REPO_NAME"

cleanup() {
    echo ""
    echo "=== Cleanup ==="
    cd /tmp

    if [[ -d "$REPO_DIR" ]]; then
        echo "Removing local repo: $REPO_DIR"
        rm -rf "$REPO_DIR"
    fi

    if gh repo view "$REPO_NAME" &>/dev/null; then
        read -p "Delete GitHub repo '$REPO_NAME'? (y/N) " -n 1 -r
        echo ""
        if [[ $REPLY =~ ^[Yy]$ ]]; then
            gh repo delete "$REPO_NAME" --yes
            echo "Deleted GitHub repo."
        else
            echo "Repo left on GitHub: https://github.com/$(gh api user -q .login)/$REPO_NAME"
        fi
    fi
}

trap cleanup EXIT

echo "=== stk manual test ==="
echo ""

# 1. Check prerequisites
echo "1. Checking prerequisites..."
command -v stk >/dev/null || { echo "Error: stk not in PATH"; exit 1; }
command -v gh >/dev/null || { echo "Error: gh CLI not installed"; exit 1; }
gh auth status &>/dev/null || { echo "Error: gh not authenticated"; exit 1; }
echo "   stk: $(stk version)"
echo "   gh:  $(gh --version | head -1)"
echo ""

# 2. Create test repo on GitHub
echo "2. Creating test repo on GitHub: $REPO_NAME"
gh repo create "$REPO_NAME" --private --clone
cd "$REPO_NAME"
echo ""

# 3. Create initial commit on main
echo "3. Setting up main branch..."
cat > README.md << 'EOF'
# Test Repo

This is a temporary repo for testing stk.
EOF
git add README.md
git commit -m "Initial commit"
git push -u origin main
echo ""

# 4. Create feature branch with stacked commits
echo "4. Creating feature branch with 3 stacked commits..."
git checkout -b feature/user-system

# Commit 1: Add user model
mkdir -p src
cat > src/user.rb << 'EOF'
class User
  attr_reader :id, :name, :email

  def initialize(id:, name:, email:)
    @id = id
    @name = name
    @email = email
  end

  def to_h
    { id: id, name: name, email: email }
  end
end
EOF
git add src/user.rb
git commit -m "Add user model"

# Commit 2: Add user validation
cat > src/user_validator.rb << 'EOF'
class UserValidator
  EMAIL_REGEX = /\A[\w+\-.]+@[a-z\d\-]+(\.[a-z\d\-]+)*\.[a-z]+\z/i

  def self.valid?(user)
    new(user).valid?
  end

  def initialize(user)
    @user = user
  end

  def valid?
    name_valid? && email_valid?
  end

  private

  def name_valid?
    @user.name && @user.name.length >= 2
  end

  def email_valid?
    @user.email && @user.email.match?(EMAIL_REGEX)
  end
end
EOF
git add src/user_validator.rb
git commit -m "Add user validation"

# Commit 3: Add user tests
mkdir -p test
cat > test/user_test.rb << 'EOF'
require 'minitest/autorun'
require_relative '../src/user'
require_relative '../src/user_validator'

class UserTest < Minitest::Test
  def test_user_creation
    user = User.new(id: 1, name: "Alice", email: "alice@example.com")
    assert_equal 1, user.id
    assert_equal "Alice", user.name
  end

  def test_user_validation_valid
    user = User.new(id: 1, name: "Alice", email: "alice@example.com")
    assert UserValidator.valid?(user)
  end

  def test_user_validation_invalid_email
    user = User.new(id: 1, name: "Alice", email: "not-an-email")
    refute UserValidator.valid?(user)
  end

  def test_user_validation_short_name
    user = User.new(id: 1, name: "A", email: "a@example.com")
    refute UserValidator.valid?(user)
  end
end
EOF
git add test/user_test.rb
git commit -m "Add user tests"

echo ""
echo "Created commits:"
git log --oneline main..HEAD
echo ""

# 5. Run stk status (should show no PRs yet)
echo "5. Running: stk status"
stk status || true
echo ""

# 6. Dry run
echo "6. Running: stk update --dry-run"
stk update --dry-run
echo ""

# 7. Prompt to create real PRs
read -p "Create real PRs? (y/N) " -n 1 -r
echo ""

if [[ $REPLY =~ ^[Yy]$ ]]; then
    echo ""
    echo "7. Running: stk update"
    stk update
    echo ""

    echo "8. Running: stk status"
    stk status
    echo ""

    echo "9. Opening PRs in browser..."
    sleep 2  # Let GitHub index the PRs
    gh pr list --web || true
    echo ""

    echo "=== Test complete ==="
    echo ""
    echo "Try these next:"
    echo "  stk status                    # Check PR status"
    echo "  stk merge <lowest-pr-number>  # Merge bottom of stack"
    echo ""
else
    echo ""
    echo "Skipped PR creation. Dry run only."
fi

echo "Press Enter to clean up..."
read
