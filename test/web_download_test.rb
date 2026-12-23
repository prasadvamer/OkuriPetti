require_relative "test_helper"
require_relative "../lib/okuripetti/link"
require_relative "../lib/okuripetti/web_download"

# Runs against a small HTTP server that can also hang up in the middle of a file.
class WebDownloadTest < Minitest::Test
  BODY = Random.new(1).bytes(300_000).freeze

  def setup
    @dir = Dir.mktmpdir
    @requests = []
    @server = TCPServer.new("127.0.0.1", 0)
    @thread = Thread.new { loop { serve(@server.accept) } }
    @base = "http://127.0.0.1:#{@server.addr[1]}"
  end

  def teardown
    @thread.kill.join
    @server.close
    FileUtils.rm_rf(@dir)
  end

  # @answer gets the method, the path and the headers. It returns the status line, the headers and the body.
  def serve(socket)
    method, path = socket.gets.split
    headers = {}
    while (line = socket.gets.chomp) != ""
      name, value = line.split(": ", 2)
      headers[name.downcase] = value
    end
    @requests << [method, path, headers]
    status, fields, body = @answer.call(method, path, headers)
    socket.write("HTTP/1.1 #{status}\r\n#{fields.map { |name, value| "#{name}: #{value}\r\n" }.join}Connection: close\r\n\r\n")
    socket.write(body) unless method == "HEAD"
  rescue Errno::EPIPE, Errno::ECONNRESET
    nil
  ensure
    socket.close
  end

  # A server that sends at most `piece` bytes before it hangs up.
  def file_server(piece: BODY.size, ranges: true, etag: -> { '"1"' })
    lambda do |_method, _path, headers|
      start = headers["range"].to_s[/\d+/].to_i
      start = 0 if !ranges || (headers["if-range"] && headers["if-range"] != etag.call)
      fields = { "Content-Length" => BODY.size - start, "ETag" => etag.call }
      fields["Content-Range"] = "bytes #{start}-#{BODY.size - 1}/#{BODY.size}" if start.positive?
      [start.positive? ? "206 Partial Content" : "200 OK", fields, BODY[start, piece]]
    end
  end

  def web(**options) = OkuriPetti::WebDownload.new(staging_dir: @dir, logger: SILENT, pause: 0, interval: 0, timeout: 2, **options)
  def link(path = "/a.bin", size: nil) = OkuriPetti::Link.new(url: @base + path, name: "a.bin", size: size)
  def error(&block) = assert_raises(OkuriPetti::WebDownload::Error, &block).message

  def test_downloads
    @answer = file_server
    seen = []
    checked = web.check(link)
    assert_equal ["a.bin", BODY.size], [checked.name, checked.size]
    path = web.call(checked) { |bytes| seen << bytes }
    assert_equal BODY, File.binread(path)
    assert_equal BODY.size, seen.last
  end

  def test_continues_after_a_lost_connection
    @answer = file_server(piece: 100_000)
    assert_equal BODY, File.binread(web.call(link(size: BODY.size)))
    assert_equal [nil, "bytes=100000-", "bytes=200000-"], @requests.map { |request| request[2]["range"] }
  end

  def test_two_links_at_the_same_time
    @thread.kill.join
    @thread = Thread.new { loop { Thread.new(@server.accept) { |socket| serve(socket) } } }
    servers = %w[/a /b].to_h { |path| [path, file_server(piece: 100_000, etag: -> { "\"#{path}\"" })] }
    @answer = ->(method, path, headers) { sleep 0.02; servers[path].call(method, path, headers) }
    source = web
    paths = servers.keys.map { |path| Thread.new { source.call(link(path, size: BODY.size)) } }.map(&:value)
    paths.each { |path| assert_equal BODY, File.binread(path) }
    @requests.each { |_method, path, headers| assert_includes [nil, "\"#{path}\""], headers["if-range"] }
  end

  def test_starts_again_when_the_server_cannot_continue
    calls = 0
    whole = file_server(ranges: false)
    cut = file_server(piece: 100_000, ranges: false)
    @answer = ->(*request) { (calls += 1) == 1 ? cut.call(*request) : whole.call(*request) }
    assert_equal BODY, File.binread(web.call(link(size: BODY.size)))
  end

  def test_starts_again_when_the_file_has_changed
    version = 0
    server = file_server(piece: 200_000, etag: -> { "\"#{[version, 2].min}\"" })
    @answer = ->(*request) { version += 1; server.call(*request) }
    assert_equal BODY, File.binread(web.call(link(size: BODY.size)))
  end

  def test_gives_up_and_leaves_nothing_behind
    @answer = ->(*) { ["503 Busy", {}, ""] }
    assert_equal "the connection was lost (HTTP 503)", error { web.call(link) }
    assert_equal 5, @requests.size
    assert_empty Dir.children(@dir)
  end

  def test_stops_when_the_disk_gets_full_and_the_size_is_unknown
    @answer = ->(*) { ["200 OK", {}, BODY] }
    assert_equal "the disk is almost full", error { web(space_left: -> { 5 }).call(link) }
  end

  def test_redirect_and_server_without_head
    @answer = lambda do |method, path, _headers|
      next ["302 Found", { "Location" => "/real%20file.zip?x=1" }, ""] if path == "/a.bin"
      next ["405 No", {}, ""] if method == "HEAD"

      ["206 Partial Content", { "Content-Range" => "bytes 0-0/4000000000", "Content-Length" => 1 }, "x"]
    end
    checked = web.check(link)
    assert_equal ["real file.zip", 4_000_000_000, "#{@base}/real%20file.zip?x=1"], [checked.name, checked.size, checked.url]
  end

  def test_names
    { 'attachment; filename="b c.mkv"' => "b c.mkv", "attachment; filename=b.mkv; size=3" => "b.mkv",
      "attachment; filename=\"x\"; filename*=UTF-8''%E0%B4%B8%20a.mkv" => "സ a.mkv",
      'attachment; filename="../../etc/x"' => "__.._etc_x" }.each do |header, name|
      @answer = ->(*) { ["200 OK", { "Content-Disposition" => header, "Content-Length" => 1 }, "x"] }
      assert_equal name, web.check(link).name
    end
    @answer = file_server
    assert_equal "സിനിമ [1].mkv", web.check(link("/സിനിമ [1].mkv")).name
  end

  def test_bad_links
    @answer = ->(*) { ["404 Not Found", {}, ""] }
    assert_equal "HTTP 404 Not Found", error { web.check(link) }
    @answer = ->(*) { ["200 OK", { "Content-Type" => "text/html; charset=utf-8" }, "<html>"] }
    assert_equal "this is a web page, not a file", error { web.check(link) }
    @answer = ->(*) { ["302 Found", { "Location" => "/a.bin" }, ""] }
    assert_equal "too many redirects", error { web.check(link) }
    assert_match "cannot reach the server", error { web.check(link.with(url: "http://127.0.0.1:1/x")) }
    assert_equal "the link is not valid", error { web.check(link.with(url: "http://")) }
  end
end
