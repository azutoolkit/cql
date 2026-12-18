# 🚀 CQL Configuration Showcase - Developer-Friendly Setup
#
# This example shows how to configure CQL using the new optimized,
# developer-friendly configuration system.

require "../../src/cql"

# === 🎯 QUICK DEVELOPMENT SETUP ===
puts "=== 🎯 Quick Development Setup ==="

CQL.configure do |config|
  # Short, memorable database connection
  config.db = "postgresql://localhost/myapp"

  # Easy log level control
  config.log_level = :debug

  # Schema auto-sync (great for development)
  config.auto_sync = true
end

# === 📊 PRODUCTION CONFIGURATION ===
puts "=== 📊 Production Configuration ==="

CQL.configure do |config|
  # Environment detection
  config.env = "production"

  # Database from environment (SQLite when DATABASE_URL is unset)
  config.db = ENV["DATABASE_URL"]? || "sqlite3://./db/production.db"

  # Performance tuning
  config.pool_size = 25
  config.monitor_performance = true

  # Security first
  config.auto_sync = false
  config.verify_schema = true

  # Caching for performance
  config.cache.on = true
  config.cache.ttl = 1.hour
  config.cache.memory_size = 5000
end

# === 💾 CACHE-FOCUSED SETUP ===
puts "=== 💾 Cache-Focused Setup ==="

CQL.configure do |config|
  config.db = "postgresql://localhost/myapp"

  # Quick cache enablement
  config.cache.on = true
  config.cache.ttl = 30.minutes
  config.cache.memory_size = 2000

  # Request-scoped caching (great for web apps)
  config.cache.request_cache = true
  config.cache.request_size = 1000

  # Fragment caching for complex queries
  config.cache.fragments = true
  config.cache.fragment_versions = true

  # Smart invalidation
  config.cache.invalidation = "transaction_aware"
end

# === 🧪 TEST CONFIGURATION ===
puts "=== 🧪 Test Configuration ==="

CQL.configure do |config|
  config.env = "test"
  config.db = "sqlite3::memory:"
  config.pool_size = 1
  config.auto_sync = true
  config.log_level = :error

  # Disable cache in tests
  config.cache.on = false
end

# === 📈 PERFORMANCE MONITORING ===
puts "=== 📈 Performance Monitoring ==="

CQL.configure do |config|
  config.db = "postgresql://localhost/myapp"

  # Enable monitoring and SQL logging
  config.monitor_performance = true
  config.sql_logging = true
  config.sql_logging_colorize = true
end

# === 🔧 EVERY SETTING ===
puts "=== 🔧 Every Setting ==="

# Every setting under its current name:
CQL.configure do |config|
  config.db = "postgresql://localhost/myapp"
  config.monitor_performance = true
  config.auto_load = true
  config.auto_sync = true
  config.verify_schema = true
  config.bootstrap = false
  config.schema_file = "app_schema.cr"
  config.schema_class = :AppSchema
  config.timezone = :utc
  config.pool_size = 10

  config.cache.on = true
  config.cache.ttl = 30.minutes
  config.cache.memory = true
  config.cache.memory_size = 2000
  config.cache.request_cache = true
  config.cache.invalidation = "timestamp"
end

puts "✅ Configuration showcase complete!"
