require "spinel-http/query"
require "spinel-http/request"

module SpinelHttp
  # The largest body each request may have: one default (Server.new's
  # max_body_bytes) and lower or higher limits for the paths under an entry
  # (its body_limits). The server asks once it has a request's head, before
  # it reads the body, so the answer depends on the target alone.
  #
  # A path is compared segment by segment, as Request#path_segments (and so
  # a router built on it) reads it: percent-decoded, empty segments dropped.
  # Compared as sent, `/%77ebhooks/x` and `//webhooks/x` would reach the
  # handler of `/webhooks/x` without its lower limit.
  class BodyLimits
    # What a Content-Length of more than 18 digits is read as (NOTES.md rule
    # 10). Every limit is below it, so such a length is over any of them.
    OVERSIZED = 1_000_000_000_000_000_000

    # An empty Hash of the type body_limits has (NOTES.md rule 5).
    # @return [Hash{String => Integer}]
    def self.no_entries
      none = { "" => 0 }
      none.delete("")
      none
    end

    # The segments of an entry's path, which is plain text as in a route, not
    # percent-encoded.
    # @param path [String]
    # @return [Array<String>]
    def self.entry_segments(path)
      segments = Array.new(0) { "" }
      path.split("/").each { |segment| segments << segment unless segment.empty? }
      segments
    end

    # The segments of a request target's path; none when it is not valid
    # text, which a router built on Request#path_segments refuses (400). A
    # plain method for the rescue (NOTES.md rule 11).
    # @param target [String]
    # @return [Array<String>]
    def self.target_segments(target)
      text = target.to_s # NOTES.md rule 3
      query = text.byteindex("?")
      path = query.nil? ? text : text.byteslice(0, query).to_s
      Request.split_path(path)
    rescue QueryMalformed
      Array.new(0) { "" }
    end

    # The bytes of `segment` before its last ".", 0 without one.
    # @param segment [String]
    # @return [Integer]
    def self.stem_bytes(segment)
      s = segment.to_s # NOTES.md rule 3
      i = s.bytesize - 1
      i -= 1 while i > 0 && s.getbyte(i) != 46
      i > 0 ? i : 0
    end

    # @param default [Integer] the limit of a path under no entry
    # @param entries [Hash{String => Integer}] path => limit
    # @raise [ArgumentError] for an entry that could never match (a path
    #   that does not start with "/" or is "/" alone) or a negative limit
    def initialize(default, entries)
      @default_limit = BodyLimits.below_oversized(default)
      @entry_paths = Array.new(0) { Array.new(0) { "" } }
      @entry_limits = Array.new(0) { 0 }
      entries.each do |path, limit|
        segments = BodyLimits.entry_segments(path)
        if segments.empty? || !path.start_with?("/")
          raise ArgumentError, "body_limits: #{path.inspect} must start with \"/\" and not be \"/\" alone"
        end
        raise ArgumentError, "body_limits: the limit of #{path.inspect} must be at least 0" if limit < 0

        @entry_paths << segments
        @entry_limits << BodyLimits.below_oversized(limit)
      end
    end

    # @param limit [Integer]
    # @return [Integer]
    def self.below_oversized(limit)
      limit < OVERSIZED ? limit : OVERSIZED - 1
    end

    # The largest body, in bytes, a request for `target` may have: the limit
    # of the longest entry its path is at or below, else the default. Of two
    # entries for the same path ("/a" and "/a/") the lower limit counts.
    # @param target [String] the request target as sent, query included
    # @return [Integer]
    def body_limit_for(target)
      return @default_limit if @entry_limits.empty?

      segments = BodyLimits.target_segments(target)
      found = @default_limit
      best = 0
      i = 0
      while i < @entry_limits.size
        rank = entry_rank(@entry_paths[i], segments)
        limit = @entry_limits[i]
        if rank > best || (rank > 0 && rank == best && limit < found)
          best = rank
          found = limit
        end
        i += 1
      end
      found
    end

    private

    # How closely `entry` covers a request's path, 0 when it does not: higher
    # for a longer entry, and for one that spells out the extension.
    #
    # The request's last segment also matches without its extension:
    # `/webhooks.json` reaches the same handler as `/webhooks` in a router
    # that reads a format there, and must not leave its limit by it.
    def entry_rank(entry, segments)
      last = entry.size - 1
      return 0 if segments.size <= last

      i = 0
      while i < last
        return 0 if entry[i] != segments[i]

        i += 1
      end
      wanted = entry[last]
      given = segments[last]
      return (entry.size * 2) + 1 if wanted == given
      return 0 if segments.size > entry.size

      stem = BodyLimits.stem_bytes(given)
      stem > 0 && given.byteslice(0, stem).to_s == wanted ? entry.size * 2 : 0
    end
  end
end
