# SpinelHttp::BodyLimits: which body limit a request target has, whatever way
# its path is spelled. That the server applies the answer is test/server.rb's
# (HTTP/1.1) and test/http2.rb's.
require "spinel-http/body_limits"
require_relative "support/check"

DEFAULT = 1000

def limits(entries)
  SpinelHttp::BodyLimits.new(DEFAULT, entries)
end

WEBHOOKS = limits({ "/webhooks/" => 10 })

test "without entries every target has the default" do
  none = SpinelHttp::BodyLimits.new(DEFAULT, SpinelHttp::BodyLimits.no_entries)
  assert_equal 1000, none.body_limit_for("/webhooks/stripe")
  assert_equal 1000, none.body_limit_for("")
end

test "an entry takes its path and what is below it, with or without the final slash" do
  bare = limits({ "/webhooks" => 10 })
  ["/webhooks", "/webhooks/", "/webhooks/stripe", "/webhooks/stripe/events?x=1", "/webhooks?a=/b"].each do |target|
    assert_equal 10, WEBHOOKS.body_limit_for(target)
    assert_equal 10, bare.body_limit_for(target)
  end
end

test "an entry takes no path that only starts with the same letters, nor one it is inside of" do
  ["/webhooksy", "/webhooks-old/x", "/", "", "*", "/api/webhooks/stripe", "/x?/webhooks/", "/Webhooks/x"].each do |target|
    assert_equal 1000, WEBHOOKS.body_limit_for(target)
  end
  deep = limits({ "/webhooks/stripe" => 10 })
  assert_equal 1000, deep.body_limit_for("/webhooks")
end

test "a path spelled another way has the limit of the path a router reads in it" do
  ["/%77ebhooks/stripe", "/webhook%73", "//webhooks//stripe", "///webhooks", "/webhooks/%zz"].each do |target|
    assert_equal 10, WEBHOOKS.body_limit_for(target)
  end
  # one segment holding a slash, dot segments and an absolute-form target
  # are other paths to Request#path_segments too
  ["/webhooks%2Fstripe", "/./webhooks/stripe", "/x/../webhooks/stripe", "http://h/webhooks/stripe"].each do |target|
    assert_equal 1000, WEBHOOKS.body_limit_for(target)
  end
end

test "an extension on the last segment does not leave the entry" do
  stripe = limits({ "/webhooks/stripe" => 10 })
  assert_equal 10, stripe.body_limit_for("/webhooks/stripe.json")
  assert_equal 10, stripe.body_limit_for("/webhooks/%73tripe%2Ejson/")
  assert_equal 1000, stripe.body_limit_for("/webhooks/stripe.json/x")
  assert_equal 1000, stripe.body_limit_for("/webhooks/.json")
  assert_equal 1000, stripe.body_limit_for("/webhooks/stripes.json")
end

test "the longest entry wins, lower or higher than the default, in any order" do
  one = limits({ "/api" => 10, "/api/uploads/" => 5000, "/api/uploads/avatar" => 20 })
  two = limits({ "/api/uploads/avatar" => 20, "/api/uploads/" => 5000, "/api" => 10 })
  [one, two].each do |l|
    assert_equal 10, l.body_limit_for("/api/notes")
    assert_equal 5000, l.body_limit_for("/api/uploads")
    assert_equal 5000, l.body_limit_for("/api/uploads/7")
    assert_equal 20, l.body_limit_for("/api/uploads/avatar")
    assert_equal 1000, l.body_limit_for("/notes")
  end
end

test "the entry naming the extension wins over the one without; of one path twice the lower limit wins" do
  l = limits({ "/feed" => 10, "/feed.json" => 5000, "/twice/" => 30, "/twice" => 20 })
  assert_equal 5000, l.body_limit_for("/feed.json")
  assert_equal 10, l.body_limit_for("/feed.xml")
  assert_equal 20, l.body_limit_for("/twice")
end

test "a non-ASCII entry is matched by its percent-encoded path" do
  l = limits({ "/日本" => 10 })
  assert_equal 10, l.body_limit_for("/%E6%97%A5%E6%9C%AC/x")
  assert_equal 10, l.body_limit_for("/%E6%97%A5%E6%9C%AC.json")
end

test "a path that is not valid UTF-8 has the default" do
  assert_equal 1000, WEBHOOKS.body_limit_for("/webhooks/%81")
end

test "no limit reaches OVERSIZED, what a Content-Length of more than 18 digits is read as" do
  huge = SpinelHttp::BodyLimits.new(2_000_000_000_000_000_000, { "/a" => 1_000_000_000_000_000_000 })
  assert huge.body_limit_for("/") < SpinelHttp::BodyLimits::OVERSIZED
  assert huge.body_limit_for("/a") < SpinelHttp::BodyLimits::OVERSIZED
end

test "an entry that could never match, or a negative limit, is an ArgumentError" do
  assert_raises("ArgumentError") { limits({ "webhooks/" => 10 }) }
  assert_raises("ArgumentError") { limits({ "/" => 10 }) }
  assert_raises("ArgumentError") { limits({ "" => 10 }) }
  assert_raises("ArgumentError") { limits({ "/webhooks" => -1 }) }
end

SpinelHttpTest.summary
