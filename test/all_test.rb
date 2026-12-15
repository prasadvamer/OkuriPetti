# Runs every test, see README.md
Dir[File.join(__dir__, "*_test.rb")].sort.each { |file| require file unless file == __FILE__ }
