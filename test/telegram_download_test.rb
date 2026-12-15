require_relative "test_helper"
require_relative "../lib/teletail/incoming_file"
require_relative "../lib/teletail/telegram_download"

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
    TeleTail::TelegramDownload.new(token: TOKEN, api_url: "http://127.0.0.1:#{@server.config[:Port]}", server_dir: @dir,
                                   staging_dir: File.join(@dir, "staging"), logger: SILENT, interval: 0.05, **options)
  end

  def file(size) = TeleTail::IncomingFile.new(id: "x", name: "movie.mkv", size: size)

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
    error = assert_raises(TeleTail::TelegramDownload::Error) { download.call(file(10)) }
    assert_match "wrong file_id", error.message
  end

  def test_wrong_size
    @answer = ->(_) { finished(9) }
    assert_raises(TeleTail::TelegramDownload::Error) { download.call(file(10)) }
  end

  def test_gives_up_when_nothing_arrives
    @answer = ->(_) { sleep 1 }
    error = assert_raises(TeleTail::TelegramDownload::Error) { download(stall_limit: 0.2).call(file(10)) }
    assert_match "no new data", error.message
  end

  def test_errors_do_not_show_the_token
    @answer = ->(_) { { ok: true, result: { file_path: File.join(@dir, TOKEN, "gone") } } }
    error = assert_raises(TeleTail::TelegramDownload::Error) { download.call(file(10)) }
    refute_match "secret", error.message
  end
end
