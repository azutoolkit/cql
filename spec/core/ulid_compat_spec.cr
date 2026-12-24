require "../spec_helper"

describe CQL::ULIDCompat do
  it "makes ids of 26 characters that start with the time" do
    first = CQL::ULIDCompat.generate
    sleep 2.milliseconds
    later = CQL::ULIDCompat.generate

    first.should match /\A[0-7][0-9A-HJKMNP-TV-Z]{25}\z/
    later[0, 10].should be > first[0, 10]
  end

  it "makes ids that sort in the order they were made, also within a millisecond" do
    ids = Array.new(5_000) { CQL::ULIDCompat.generate }

    ids.should eq ids.sort
    ids.uniq.size.should eq 5_000
  end

  it "keeps the order when the clock goes back" do
    now = Time.utc
    before = CQL::ULIDCompat.generate(now)

    CQL::ULIDCompat.generate(now - 1.minute).should be > before
  end
end
