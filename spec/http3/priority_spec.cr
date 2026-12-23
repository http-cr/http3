require "../spec_helper"

describe HTTP3::Priority do
  describe ".new" do
    it "creates default priority" do
      priority = HTTP3::Priority.new
      priority.urgency.should eq(3_u8)
      priority.incremental.should eq(false)
    end

    it "creates priority with custom values" do
      priority = HTTP3::Priority.new(urgency: 5_u8, incremental: true)
      priority.urgency.should eq(5_u8)
      priority.incremental.should eq(true)
    end

    it "rejects urgency > 7" do
      expect_raises(ArgumentError, /Urgency must be between 0 and 7/) do
        HTTP3::Priority.new(urgency: 8_u8)
      end
    end
  end

  describe ".parse" do
    it "parses urgency only" do
      priority = HTTP3::Priority.parse("u=0")
      priority.urgency.should eq(0_u8)
      priority.incremental.should eq(false)
    end

    it "parses urgency and incremental" do
      priority = HTTP3::Priority.parse("u=5, i")
      priority.urgency.should eq(5_u8)
      priority.incremental.should eq(true)
    end

    it "parses urgency and incremental with structured syntax" do
      priority = HTTP3::Priority.parse("u=2, i=?1")
      priority.urgency.should eq(2_u8)
      priority.incremental.should eq(true)
    end

    it "parses incremental only" do
      priority = HTTP3::Priority.parse("i")
      priority.urgency.should eq(3_u8) # default
      priority.incremental.should eq(true)
    end

    it "parses with whitespace" do
      priority = HTTP3::Priority.parse("u=7 , i")
      priority.urgency.should eq(7_u8)
      priority.incremental.should eq(true)
    end

    it "rejects urgency > 7" do
      expect_raises(ArgumentError, /Urgency must be between 0 and 7/) do
        HTTP3::Priority.parse("u=8")
      end
    end

    it "ignores unknown parameters" do
      priority = HTTP3::Priority.parse("u=1, unknown=value, i")
      priority.urgency.should eq(1_u8)
      priority.incremental.should eq(true)
    end
  end

  describe "#to_s" do
    it "formats urgency only" do
      priority = HTTP3::Priority.new(urgency: 0_u8)
      priority.to_s.should eq("u=0")
    end

    it "formats urgency and incremental" do
      priority = HTTP3::Priority.new(urgency: 5_u8, incremental: true)
      priority.to_s.should eq("u=5, i")
    end

    it "formats default priority" do
      priority = HTTP3::Priority.new
      priority.to_s.should eq("u=3")
    end
  end

  describe "round-trip" do
    it "parses and formats correctly" do
      original = "u=2, i"
      priority = HTTP3::Priority.parse(original)
      priority.to_s.should eq(original)
    end

    it "normalizes format" do
      priority = HTTP3::Priority.parse("u=7 ,  i=?1")
      priority.to_s.should eq("u=7, i")
    end
  end
end
