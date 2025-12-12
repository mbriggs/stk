# frozen_string_literal: true

require 'minitest/autorun'
require 'ostruct'

# Load the library
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'stk'

# Load test support files
Dir[File.expand_path('support/**/*.rb', __dir__)].sort.each { |f| require f }
