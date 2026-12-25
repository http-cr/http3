require "../spec_helper"

private def parse(value, default = HTTP3::Priority.new)
  priority = HTTP3::Priority.parse(value, default)
  {priority.urgency, priority.incremental?}
end

describe HTTP3::Priority do
  it "parses the Priority header" do
    parse("").should eq({3, false})
    parse("u=0").should eq({0, false})
    parse("i").should eq({3, true})
    parse("u=7,i").should eq({7, true})
    parse("  i=?1 , u=5").should eq({5, true})
    parse("u=1;x=2, i;y").should eq({1, true})
    parse("u=1, u=2, i, i=?0").should eq({2, false})
  end

  it "ignores what it does not understand" do
    parse("u=8, i=1").should eq({3, false})
    parse("u=-1").should eq({3, false})
    parse("u=1.5").should eq({3, false})
    parse("u, a=b, \u{1}, u=4").should eq({4, false})
    parse("U=1, I").should eq({3, false})
    parse("u=1\n, u=\u{665}").should eq({1, false})
    parse(String.new(Bytes[0xff, 0x75, 0x2c, 0x69])).should eq({3, true})
  end

  it "takes what is missing from the default" do
    default = HTTP3::Priority.new(5, incremental: true)
    parse("", default).should eq({5, true})
    parse("u=1", default).should eq({1, true})
    parse("i=?0", default).should eq({5, false})
  end

  it "is written without defaults" do
    HTTP3::Priority.new.to_s.should eq ""
    HTTP3::Priority.new(0).to_s.should eq "u=0"
    HTTP3::Priority.new(incremental: true).to_s.should eq "i"
    HTTP3::Priority.new(6, incremental: true).to_s.should eq "u=6, i"
  end

  it "has an urgency from 0 to 7" do
    expect_raises(ArgumentError) { HTTP3::Priority.new(8) }
    expect_raises(ArgumentError) { HTTP3::Priority.new(-1) }
  end
end
