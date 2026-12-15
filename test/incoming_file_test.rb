require_relative "test_helper"
require_relative "../lib/okuripetti/incoming_file"

class IncomingFileTest < Minitest::Test
  def telegram(fields)
    Telegram::Bot::Types::Message.new({ message_id: 1, date: 0, chat: { id: 1, type: "private" } }.merge(fields))
  end

  def test_document_over_4_gb
    file = OkuriPetti::IncomingFile.from_message(
      telegram(document: { file_id: "a", file_unique_id: "u", file_name: "movie.mkv", file_size: 5_000_000_000 })
    )
    assert_equal ["a", "movie.mkv", 5_000_000_000, "u"], file.deconstruct_keys(nil).values
  end

  def test_photo_takes_the_largest_and_gets_a_name
    photo = [1, 2].map { |n| { file_id: "f#{n}", file_unique_id: "u#{n}", width: n, height: n, file_size: n } }
    file = OkuriPetti::IncomingFile.from_message(telegram(photo: photo))
    assert_equal "f2", file.id
    assert_equal "photo_u2.jpg", file.name
  end

  def test_text_has_no_file
    assert_nil OkuriPetti::IncomingFile.from_message(telegram(text: "hi"))
  end

  def test_names_stay_inside_the_folder
    assert_equal "__.._etc_passwd", OkuriPetti::IncomingFile.safe_name("../../etc/passwd")
    assert_equal "_rf", OkuriPetti::IncomingFile.safe_name("-rf")
    assert_equal "_", OkuriPetti::IncomingFile.safe_name("..")
    assert_equal "file", OkuriPetti::IncomingFile.safe_name(" ")
  end

  def test_long_malayalam_name_keeps_its_extension
    name = OkuriPetti::IncomingFile.safe_name("#{'സിനിമ' * 60}.mkv")
    assert_operator name.bytesize, :<=, 200
    assert name.valid_encoding?
    assert name.end_with?(".mkv")
  end
end
