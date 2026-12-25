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
  # dot segments and an absolute-form target are other paths to
  # Request#path_segments too
  ["/./webhooks/stripe", "/x/../webhooks/stripe", "http://h/webhooks/stripe"].each do |target|
    assert_equal 1000, WEBHOOKS.body_limit_for(target)
  end
end

test "an encoded slash is read both ways, and the lower limit applies" do
  # Request#path_segments keeps "private/x" one segment; a router's
  # catch-all route joins the segments with "/" again
  l = limits({ "/files/" => 100, "/files/private/" => 10, "/files/big/" => 5000 })
  ["/files/private%2Fx", "/files/private%2fx.json", "/files/%2Fprivate/x", "/files/private%2F", "/files%2Fprivate/x"].each do |target|
    assert_equal 10, l.body_limit_for(target)
  end
  assert_equal 5000, l.body_limit_for("/files/big/x")
  assert_equal 100, l.body_limit_for("/files/big%2Fx")
  assert_equal 1000, limits({ "/files/big/" => 5000 }).body_limit_for("/files%2Fbig/x")
end

test "with an encoded slash every entry above the split path counts, not only the longest" do
  # a route with a parameter after its catch-all reads "a%2Fprivate" as two
  # segments and "big%2Fx" as one, so the raised entry is not what it reaches
  l = limits({ "/files/a/private" => 10, "/files/a/private/big" => 5000 })
  ["/files/a%2Fprivate/big%2Fx", "/files/a%2Fprivate/big", "/files/a/private%2Fbig.json",
   "/files/a/private/big/x%2Fy"].each do |target|
    assert_equal 10, l.body_limit_for(target)
  end
  assert_equal 5000, l.body_limit_for("/files/a/private/big/x")
end

test "an extension lowers a limit and never raises one" do
  l = limits({ "/files/" => 100, "/files/big" => 5000 })
  assert_equal 5000, l.body_limit_for("/files/%62ig/")
  ["/files/big.json", "/files/big.a-b", "/files/big.", "/files/big%2Ejson"].each do |target|
    assert_equal 100, l.body_limit_for(target)
  end
  assert_equal 5000, l.body_limit_for("/files/big/a.json")
  assert_equal 1000, limits({ "/big" => 5000 }).body_limit_for("/big.json")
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

test "an entry naming the extension holds for that spelling alone" do
  l = limits({ "/feed" => 10, "/feed.json" => 5000 })
  assert_equal 5000, l.body_limit_for("/feed.json")
  assert_equal 10, l.body_limit_for("/feed.xml")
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

test "an entry that could never match, one path twice, or a negative limit, is an ArgumentError" do
  assert_raises("ArgumentError") { limits({ "webhooks/" => 10 }) }
  assert_raises("ArgumentError") { limits({ "/" => 10 }) }
  assert_raises("ArgumentError") { limits({ "" => 10 }) }
  assert_raises("ArgumentError") { limits({ "/webhooks" => -1 }) }
  assert_raises("ArgumentError") { limits({ "/webhooks" => 10, "/webhooks/" => 20 }) }
end

SpinelHttpTest.summary
