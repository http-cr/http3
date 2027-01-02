require "./spec_helper"

describe HTTP3 do
  it "has the version of the shard" do
    HTTP3::VERSION.should match(/\A\d+\.\d+\.\d+\z/)
    File.read("#{__DIR__}/../shard.yml").should contain "version: #{HTTP3::VERSION}\n"
  end
end
