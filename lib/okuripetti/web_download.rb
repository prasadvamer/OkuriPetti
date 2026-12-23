require "fileutils"
require "net/http"
require "securerandom"
require "uri"
require_relative "formats"
require_relative "incoming_file"

module OkuriPetti
  # Downloads a file from an HTTP(S) link to staging. After a lost connection it goes on
  # where it stopped, if the server can do that.
  class WebDownload
    class Error < StandardError; end
    # The connection was lost, or the server had a temporary problem. We try again.
    class Interrupted < StandardError; end

    LOST = [Timeout::Error, SystemCallError, SocketError, IOError, OpenSSL::SSL::SSLError, Net::HTTPBadResponse, Net::ProtocolError].freeze
    REDIRECTS = 10
    HEADERS = {
      "User-Agent" => "Mozilla/5.0 (compatible; OkuriPetti)",
      "Accept" => "*/*",
      "Accept-Encoding" => "identity" # the size and the position must be those of the file itself
    }.freeze

    # tries: how often we continue without getting a single new byte.
    # space_left: returns the free bytes, for files whose size we do not know.
    def initialize(staging_dir:, logger:, space_left: -> { Float::INFINITY }, tries: 5, pause: 5, interval: 3, timeout: 60)
      @staging_dir = staging_dir
      @logger = logger
      @space_left = space_left
      @tries = tries
      @pause = pause
      @interval = interval
      @timeout = timeout
    end

    # Returns the link with its real address, name and size.
    def check(link)
      address, response = head(link.url)
      raise Error, Formats.error(:web_page) if response["content-type"].to_s.match?(%r{\A(text/html|application/xhtml)}i) &&
                                                        !response["content-disposition"].to_s.match?(/attachment/i)

      size = response["content-range"] ? response["content-range"][%r{/(\d+)\z}, 1] : response["content-length"]
      link.with(url: address.to_s, name: file_name(response, address), size: size&.to_i)
    rescue *LOST => e
      raise Error, Formats.error(:cannot_reach, reason: e.class.name.split("::").last)
    end

    # Returns the path of the staged file. Calls the block with the downloaded bytes.
    def call(link, &progress)
      id = SecureRandom.hex(4)
      folder = File.join(@staging_dir, ".#{id}") # hidden until the file is complete
      FileUtils.mkdir_p(folder)
      File.open(File.join(folder, link.name), "wb") { |file| fill(file, link, &progress) }
      File.rename(folder, File.join(@staging_dir, id))
      File.join(@staging_dir, id, link.name)
    ensure
      FileUtils.rm_rf(folder) if folder
    end

    private

    # Some servers refuse HEAD. Then we ask for the first byte with GET.
    def head(url)
      address, response = follow(url, Net::HTTP::Head)
      address, response = follow(url, Net::HTTP::Get, "Range" => "bytes=0-0") unless response.is_a?(Net::HTTPSuccess)
      raise Error, "HTTP #{response.code} #{response.message}".strip unless response.is_a?(Net::HTTPSuccess)

      [address, response]
    end

    def follow(url, method, headers = {})
      address = parse(url)
      REDIRECTS.times do
        # The block ends the request without reading the body.
        response = connect(address, method, headers) { |answer| break answer }
        return [address, response] unless response.is_a?(Net::HTTPRedirection) && response["location"]

        address = parse(URI.join(address, escape(response["location"])).to_s)
      end
      raise Error, Formats.error(:too_many_redirects)
    rescue URI::Error
      raise Error, Formats.error(:bad_link)
    end

    def connect(address, method, headers, &block)
      http = Net::HTTP.new(address.host, address.port)
      http.use_ssl = address.is_a?(URI::HTTPS)
      http.open_timeout = 20
      http.read_timeout = @timeout
      http.max_retries = 0
      request = method.new(address, HEADERS.merge(headers))
      request.basic_auth(URI.decode_uri_component(address.user), URI.decode_uri_component(address.password.to_s)) if address.user
      http.start { http.request(request, &block) }
    end

    def fill(file, link, &progress)
      failures = 0
      state = {} # version: of the file on the server
      begin
        before = file.pos
        receive(file, link, state, &progress)
      rescue Interrupted, *LOST => e
        raise Error, Formats.error(:disk_full) if e.is_a?(Errno::ENOSPC)

        failures = file.pos > before ? 1 : failures + 1
        if failures >= @tries
          # Other messages can contain the address, which must not get into the chat.
          raise Error, Formats.error(:connection_lost, reason: e.is_a?(Interrupted) ? e.message : e.class.name.split("::").last)
        end

        @logger.warn("Link: #{e.class}, going on at #{file.pos} bytes")
        sleep(@pause)
        retry
      end
    end

    # Gets the rest of the file, from the position where it ends now.
    def receive(file, link, state)
      headers = {}
      if file.pos.positive?
        headers["Range"] = "bytes=#{file.pos}-"
        headers["If-Range"] = state[:version] if state[:version] # a changed file starts again
      else
        state[:version] = nil
      end
      connect(parse(link.url), Net::HTTP::Get, headers) do |response|
        accept(response, file, state)
        shown_at = 0
        response.read_body do |part|
          file.write(part)
          next if clock - shown_at < @interval

          shown_at = clock
          raise Error, Formats.error(:disk_almost_full) if link.size.nil? && @space_left.call < 1_000_000_000

          yield file.pos if block_given?
        end
      end
      raise Interrupted, Formats.error(:incomplete, done: file.pos, total: link.size) if link.size && file.pos < link.size
      raise Error, Formats.error(:wrong_size, done: file.pos, total: link.size) if link.size && file.pos > link.size
    end

    def accept(response, file, state)
      case response
      when Net::HTTPPartialContent
        start = response["content-range"].to_s[/bytes (\d+)-/, 1].to_i
        raise Error, Formats.error(:wrong_part) if start != file.pos
      when Net::HTTPSuccess # the whole file: the server cannot continue, or the file has changed
        file.rewind
        file.truncate(0)
      when Net::HTTPServerError, Net::HTTPTooManyRequests, Net::HTTPRequestTimeout
        raise Interrupted, "HTTP #{response.code}"
      else
        raise Error, "HTTP #{response.code} #{response.message}".strip
      end
      # A weak ETag ("W/...") may not be used to continue a file.
      etag = response["etag"]
      state[:version] = etag && !etag.start_with?("W/") ? etag : response["last-modified"]
    end

    def file_name(response, address)
      header = response["content-disposition"].to_s
      name = header[/filename\*\s*=\s*UTF-8'[^']*'([^;]+)/i, 1]
      name = decode(name.strip) if name
      name ||= header[/filename\s*=\s*"((?:\\.|[^"])*)"/i, 1]&.gsub(/\\(.)/, '\1') || header[/filename\s*=\s*([^;"]+)/i, 1]
      name = decode(File.basename(address.path.to_s)) if name.to_s.strip.empty?
      IncomingFile.safe_name(name.dup.force_encoding("UTF-8"))
    end

    def decode(text)
      URI.decode_uri_component(text)
    rescue ArgumentError
      text
    end

    def parse(url)
      address = URI.parse(escape(url))
      raise Error, Formats.error(:bad_link) unless address.is_a?(URI::HTTP) && !address.host.to_s.empty?

      address
    rescue URI::Error
      raise Error, Formats.error(:bad_link)
    end

    # Links often contain letters or spaces that should be escaped.
    def escape(url) = url.gsub(/[^\x21-\x7e]|[\[\]{}|\\^`"<>]/) { |char| char.bytes.map { |byte| format("%%%02X", byte) }.join }

    def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
