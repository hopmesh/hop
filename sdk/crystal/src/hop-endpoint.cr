# `require "hop-endpoint"`: shards installs this library under its shard name, so `require "hop"` does
# not resolve in an application that depends on it.
require "./hop"
