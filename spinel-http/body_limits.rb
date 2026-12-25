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
  #
  # Two things have more than one reading, and which one a route takes is the
  # router's business: an encoded slash (`/files/private%2Fx` is one segment,
  # or, joined by a catch-all route, two) and an extension on the last
  # segment (`/files/big.json`, a format or part of the name). Then the
  # lowest limit of the readings applies: a client chooses the spelling, and
  # must neither leave a lower limit by it nor carry a higher one along.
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

    # The bytes of `segment` before its last ".", 0 without one. Any
    # extension counts, not only what some router takes for a format: the
    # reading without it can only lower a limit.
    # @param segment [String]
    # @return [Integer]
    def self.stem_bytes(segment)
      s = segment.to_s # NOTES.md rule 3
      i = s.bytesize - 1
      i -= 1 while i > 0 && s.getbyte(i) != 46
      i > 0 ? i : 0
    end

    # Whether a decoded segment holds a "/" (it was sent as "%2F").
    # @param segments [Array<String>]
    # @return [Boolean]
    def self.slash_inside?(segments)
      segments.any? { |segment| segment.include?("/") }
    end

    # @param default [Integer] the limit of a path under no entry
    # @param entries [Hash{String => Integer}] path => limit
    # @raise [ArgumentError] for an entry that could never match (a path
    #   that does not start with "/" or is "/" alone), two entries for one
    #   path ("/a" and "/a/"), or a negative limit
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

        if @entry_paths.any? { |known| known.join("/") == segments.join("/") }
          raise ArgumentError, "body_limits: #{path.inspect} is the path of another entry too"
        end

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
    # of the longest entry its path is at or below, else the default; the
    # lowest such limit when the path has several readings.
    # @param target [String] the request target as sent, query included
    # @return [Integer]
    def body_limit_for(target)
      return @default_limit if @entry_limits.empty?

      segments = BodyLimits.target_segments(target)
      limit = reading_limit(segments)
      return limit unless BodyLimits.slash_inside?(segments)

      split = reading_limit(BodyLimits.entry_segments(segments.join("/")))
      split < limit ? split : limit
    end

    private

    # The limit of the path `segments` name, with the last one whole and
    # without its extension, the lower of the two; only the first when an
    # entry is that very path, extension included.
    def reading_limit(segments)
      whole = longest_entry(segments)
      limit = entry_limit(whole)
      return limit if segments.empty? || (whole >= 0 && @entry_paths[whole].size == segments.size)

      last = segments[segments.size - 1]
      stem = BodyLimits.stem_bytes(last)
      return limit if stem == 0

      cut = segments[0, segments.size - 1]
      cut << last.byteslice(0, stem).to_s
      bare = entry_limit(longest_entry(cut))
      bare < limit ? bare : limit
    end

    # The index of the longest entry `segments` are at or below, -1 for none.
    def longest_entry(segments)
      found = -1
      longest = 0
      i = 0
      while i < @entry_paths.size
        entry = @entry_paths[i]
        if entry.size > longest && covers?(entry, segments)
          longest = entry.size
          found = i
        end
        i += 1
      end
      found
    end

    def entry_limit(index)
      index < 0 ? @default_limit : @entry_limits[index]
    end

    def covers?(entry, segments)
      return false if segments.size < entry.size

      i = 0
      while i < entry.size
        return false if entry[i] != segments[i]

        i += 1
      end
      true
    end
  end
end
