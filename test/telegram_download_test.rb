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

  def part(name, bytes, minutes: 0)
    path = File.join(@temp, name)
    File.write(path, "a" * bytes)
    FileUtils.touch(path, mtime: Time.now - minutes * 60)
    path
  end

  def listed(source) = source.unfinished.map { |file| [File.basename(file.path), file.name] }

  # A test cannot set the time of the last change of the inode, so idle is short here.
  def test_unfinished_downloads
    part("8", 50_000)
    part("9", 90_000)
    documents = File.join(@dir, TOKEN, "documents")
    FileUtils.mkdir_p(documents)
    File.write(File.join(documents, "file_1.mkv"), "a" * 10_000) # complete, but nobody asked for it any more
    File.write(File.join(@dir, TOKEN, "td.binlog"), "a")
    assert_empty download.unfinished # they have just changed
    sleep 0.3
    source = download(idle: 0.2)
    assert_equal [["9", nil], ["8", nil], ["file_1.mkv", nil]], listed(source)
    assert_operator source.unfinished.first.bytes, :>=, 90_000
    list = source.unfinished
    File.write(File.join(@temp, "8"), "more") # changed since the list
    File.delete(File.join(@temp, "9"))
    deleted, kept = source.delete_unfinished(list)
    assert_equal [%w[file_1.mkv], %w[8]], [deleted, kept].map { |files| files.map { |file| File.basename(file.path) } }
    assert_equal ["8", "td.binlog"], Dir.glob("**/*", base: File.join(@dir, TOKEN)).map { |path| File.basename(path) }.sort - %w[documents temp]
  end

  def test_a_running_download_is_never_unfinished
    part("6", 50_000)
    answer_when_released # its part is "7"
    source = download(idle: 0.2)
    list = nil
    sleep 0.3
    list = source.unfinished
    cancelled(source, file(200_000))
    sleep 0.3
    assert_equal ["6"], listed(source).map(&:first) # "7" does not change, but the server still has it
    seven = OkuriPetti::TelegramDownload::Unfinished.new(path: File.join(@temp, "7"), name: nil, bytes: 1, time: Time.now)
    assert_equal [list, [seven]], source.delete_unfinished([*list, seven])
    assert_path_exists File.join(@temp, "7")
    @release << true
    wait_until { @made }
  end

  # The server could go on with an old part.
  def test_nothing_is_unfinished_while_a_download_has_no_part
    part("6", 50_000)
    go_on = Queue.new
    @answer = ->(_) { go_on.pop && REFUSED }
    source = download(idle: 0.1)
    sleep 0.2
    thread = Thread.new { source.call(file(10)) }
    thread.report_on_exception = false
    wait_until { @calls == 1 }
    list = source.unfinished
    assert_empty list
    go_on << 1
    assert_raises(OkuriPetti::TelegramDownload::Error) { thread.join }
    wait_until { listed(source) == [["6", nil]] }
  end

  def test_the_name_is_known_after_a_restart
    answer_when_released
    cancelled(download, file(200_000))
    sleep 0.3
    assert_equal [["7", "movie.mkv"]], listed(download(idle: 0.2)) # a new bot, which knows no downloads
    @release << true
    wait_until { @made }
    File.write(File.join(@dir, "staging", ".unfinished.json"), "broken")
    assert_equal [["7", nil]], listed(download(idle: 0))
  end

  # The server uses the name of a deleted part again, for a download that is not certain.
  def test_no_name_rather_than_a_wrong_one
    names = File.join(@dir, "staging", ".unfinished.json")
    FileUtils.mkdir_p(File.dirname(names))
    File.write(names, JSON.generate("7" => "old.mkv", "5" => "gone.mkv"))
    go_on = Queue.new
    @answer = ->(_) { go_on.pop && REFUSED }
    source = download(interval: 0.3)
    threads = %w[1 2].map { |id| Thread.new { source.call(file(10).with(id: id, key: id)) }.tap { |thread| thread.report_on_exception = false } }
    wait_until { @calls == 2 }
    part("7", 50_000)
    wait_until { JSON.parse(File.read(names)) == {} }
    threads.each(&:kill)
    2.times { go_on << 1 }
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
