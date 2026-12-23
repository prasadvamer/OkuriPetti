require_relative "test_helper"
require_relative "../lib/okuripetti/incoming_file"
require_relative "../lib/okuripetti/telegram_download"

# Runs against a small fake of the Bot API server in local mode.
class TelegramDownloadTest < Minitest::Test
  TOKEN = "1:secret".freeze

  def setup
    @dir = Dir.mktmpdir
    @temp = File.join(@dir, TOKEN, "temp")
    FileUtils.mkdir_p(@temp)
    @calls = 0
    @server = WEBrick::HTTPServer.new(Port: 0, BindAddress: "127.0.0.1", Logger: WEBrick::Log.new(IO::NULL), AccessLog: [])
    @server.mount_proc("/bot#{TOKEN}/getFile") do |_request, response|
      @calls += 1
      response.body = JSON.generate(@answer.call(@calls))
    end
    @thread = Thread.new { @server.start }
  end

  def teardown
    sleep 0.01 until @server.status == :Running
    @server.shutdown
    @thread.join # otherwise Ruby can hang when it exits
    FileUtils.rm_rf(@dir)
  end

  def download(**options)
    OkuriPetti::TelegramDownload.new(token: TOKEN, api_url: "http://127.0.0.1:#{@server.config[:Port]}", server_dir: @dir,
                                   staging_dir: File.join(@dir, "staging"), logger: SILENT, interval: 0.05, **options)
  end

  def file(size) = OkuriPetti::IncomingFile.new(id: "x", name: "movie.mkv", size: size)

  def finished(size)
    path = File.join(@dir, TOKEN, "file_0.mkv")
    File.write(path, "a" * size)
    { ok: true, result: { file_id: "x", file_unique_id: "u", file_path: path } }
  end

  def test_moves_the_file_and_reports_progress
    @answer = lambda do |_|
      File.open(File.join(@temp, "7"), "w") do |part|
        3.times { part.write("a" * 100_000); part.fsync; sleep 0.15 }
      end
      finished(300_000)
    end
    seen = []
    path = download.call(file(300_000)) { |bytes| seen << bytes }
    assert_equal "movie.mkv", File.basename(path)
    assert_equal 300_000, File.size(path)
    refute File.exist?(File.join(@dir, TOKEN, "file_0.mkv"))
    assert_operator seen.size, :>=, 2
    assert_equal seen.sort, seen
  end

  def test_asks_again_after_a_timeout_and_a_server_error
    @answer = lambda do |call|
      sleep 0.6 if call == 1
      call < 3 ? { ok: false, error_code: 500, description: "restart" } : finished(10)
    end
    assert File.exist?(download(read_timeout: 0.2).call(file(10)))
    assert_operator @calls, :>=, 3
  end

  def test_telegram_refuses
    @answer = ->(_) { { ok: false, error_code: 400, description: "Bad Request: wrong file_id" } }
    error = assert_raises(OkuriPetti::TelegramDownload::Error) { download.call(file(10)) }
    assert_match "wrong file_id", error.message
    assert_equal 1, @calls # no data, so no other try
  end

  REFUSED = { ok: false, error_code: 400, description: "Bad Request: wrong file_id or the file is temporarily unavailable" }.freeze

  def receive(bytes) = File.open(File.join(@temp, "7"), "a") { |part| part.write("a" * bytes); part.fsync }

  def test_goes_on_when_telegram_refuses_in_the_middle
    @answer = lambda do |call|
      receive(50_000) if call != 2 # the second try brings nothing
      sleep 0.15
      call < 4 ? REFUSED : finished(10)
    end
    seen = []
    assert File.exist?(download(pause: 0, tries: 3).call(file(10)) { |bytes| seen << bytes })
    assert_equal 4, @calls
    assert_operator seen.last, :>=, 150_000 # the old part counts too
  end

  def test_gives_up_when_telegram_goes_on_refusing
    @answer = lambda do |call|
      receive(50_000) if call == 1
      sleep 0.15
      REFUSED
    end
    error = assert_raises(OkuriPetti::TelegramDownload::Error) { download(pause: 0, tries: 3).call(file(10)) }
    assert_match "temporarily unavailable", error.message
    assert_equal 3, @calls
  end

  def test_wrong_size
    @answer = ->(_) { finished(9) }
    assert_raises(OkuriPetti::TelegramDownload::Error) { download.call(file(10)) }
  end

  def test_gives_up_when_nothing_arrives
    @answer = ->(_) { sleep 1 }
    error = assert_raises(OkuriPetti::TelegramDownload::Error) { download(stall_limit: 0.2).call(file(10)) }
    assert_match "no new data", error.message
  end

  # Starts a download that the user cancels in the middle.
  def cancelled(download, file)
    thread = Thread.new { download.call(file) }
    thread.report_on_exception = false
    wait_until { @calls.positive? && !Dir.empty?(@temp) }
    sleep 0.1
    thread.raise(Interrupt)
    assert_raises(Interrupt) { thread.join }
  end

  def answer_when_released
    @release = Queue.new
    @answer = lambda do |_|
      File.write(File.join(@temp, "7"), "a" * 50_000)
      @release.pop
      finished(10).tap { @made = true }
    end
  end

  def test_the_file_of_a_cancelled_download_is_deleted
    answer_when_released
    cancelled(download, file(10))
    @release << true
    wait_until { @made }
    wait_until { !File.exist?(File.join(@dir, TOKEN, "file_0.mkv")) }
  end

  def test_the_same_file_again_goes_on_with_the_cancelled_download
    answer_when_released
    source = download
    cancelled(source, file(10))
    @release << true
    path = source.call(file(10).with(id: "other id", key: "x"))
    sleep 0.1
    assert_equal 10, File.size(path)
    assert_equal 1, @calls
  end

  def test_a_cancelled_download_is_known_until_it_ends
    answer_when_released
    source = download
    movie = file(200_000)
    assert_equal [[], 0], [source.cancelled, source.missing]
    cancelled(source, movie)
    assert_equal [movie], source.cancelled
    assert_includes 140_000..150_000, source.missing # 50 kB are on the disk, in whole blocks
    assert_equal 0, source.missing(movie.with(id: "other id")) # the same file goes on with this download
    @release << true
    wait_until { source.cancelled.empty? }
    assert_equal 0, source.missing
  end

  def test_a_download_that_stalls_is_not_shown_as_cancelled
    @answer = ->(_) { sleep 1 }
    source = download(stall_limit: 0.2)
    assert_raises(OkuriPetti::TelegramDownload::Error) { source.call(file(10)) }
    assert_empty source.cancelled
    assert_equal 10, source.missing # but the server can still write it
  end

  # Two downloads whose parts are both in the temp folder.
  def test_two_downloads_show_their_own_progress
    go_on = { "1" => Queue.new, "2" => Queue.new }
    @server.mount_proc("/bot#{TOKEN}/getFile") do |request, response|
      id = JSON.parse(request.body)["file_id"]
      part = File.join(@temp, "part#{id}")
      File.write(part, "a" * 100_000 * id.to_i)
      go_on[id].pop
      File.delete(part)
      path = File.join(@dir, TOKEN, "file_#{id}")
      File.write(path, id * 10)
      response.body = JSON.generate(ok: true, result: { file_path: path })
    end
    source = download
    seen = { "1" => [], "2" => [] }
    threads = %w[1 2].map do |id|
      thread = Thread.new { source.call(file(10).with(id: id, key: id)) { |bytes| seen[id] << bytes } }
      wait_until { seen[id].any? }
      thread
    end
    go_on.each_value { |queue| queue << 1 }
    assert_equal ["1" * 10, "2" * 10], threads.map { |thread| File.read(thread.value) }
    assert_operator seen["1"].max, :<, 150_000
    assert_operator seen["2"].min, :>=, 200_000
  end

  def test_errors_do_not_show_the_token
    @answer = ->(_) { { ok: true, result: { file_path: File.join(@dir, TOKEN, "gone") } } }
    error = assert_raises(OkuriPetti::TelegramDownload::Error) { download.call(file(10)) }
    refute_match "secret", error.message
  end
end
