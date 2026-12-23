require "uri"

module OkuriPetti
  # An HTTP(S) link to a file. The name and size are only known after WebDownload#check.
  # Until then it is called "link", because the bot must not repeat the address in the chat.
  Link = Data.define(:url, :name, :size) do
    def named? = name != "link"

    # Returns the first link in a Telegram message, or nil.
    def self.from_message(message)
      text = message.text.to_s
      hidden = message.entities.to_a.find { |entity| entity.type == "text_link" }&.url
      url = text[%r{https?://[^\s<>"]+}i]&.sub(/[.,;:!?'*_]+\z/, "") || hidden
      # "(see https://example.com/a.zip)"
      url = url.chomp(")") if url && url.count(")") > url.count("(")
      new(url: url, name: "link", size: nil) if url&.match?(%r{\Ahttps?://}i)
    end
  end
end
