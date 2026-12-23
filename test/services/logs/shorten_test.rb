require "test_helper"

class Logs::ShortenTest < ActiveSupport::TestCase
  test "leaves text up to the limit alone" do
    assert_equal "x" * 200, Logs::Shorten.middle("x" * 200, 200)
    assert_nil Logs::Shorten.middle(nil, 200)
  end

  test "cuts the middle, keeps both ends and says how much went" do
    text = "START" + ("m" * 5_000) + "END"

    short = Logs::Shorten.middle(text, 1_000)

    assert short.start_with?("STARTm")
    assert short.end_with?("mEND")
    left_out = short[/… \[(\d+) characters left out\] …/, 1].to_i
    kept = short.sub(/ … \[.*\] … /, "")
    assert_equal text.length, kept.length + left_out
  end

  test "is never longer than the limit, so shortening twice is the same as once" do
    short = Logs::Shorten.middle("é" * 100_000, 1_000)

    assert_operator short.length, :<=, 1_000
    assert_equal short, Logs::Shorten.middle(short, 1_000)
  end

  test "strings shortens text at any depth and nothing else" do
    long = "v" * 500
    value = {"kvlistValue" => {"values" => [{"key" => "sql", "value" => {"stringValue" => long}}, {"n" => 3, "ok" => true, "none" => nil}]}}

    result = Logs::Shorten.strings(value, 200)

    assert_operator result.dig("kvlistValue", "values", 0, "value", "stringValue").length, :<=, 200
    assert_equal({"n" => 3, "ok" => true, "none" => nil}, result.dig("kvlistValue", "values", 1))
    assert_equal long, value.dig("kvlistValue", "values", 0, "value", "stringValue"), "the original isn't touched"
  end
end
