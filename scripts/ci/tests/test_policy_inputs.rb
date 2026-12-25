# frozen_string_literal: true
require 'minitest/autorun'
require 'tmpdir'
require_relative '../materialize_policy_inputs'

class PolicyInputsTest < Minitest::Test
  SHA = 'a' * 40
  TREE = 'b' * 40
  REPO = 'sbolel/test-repo'

  class Client
    attr_reader :requests
    def initialize(responses)
      @responses = responses
      @requests = []
    end

    def get(path)
      @requests << path
      @responses.fetch(path)
    end
  end

  def mock(entries, blobs = {})
    Client.new({
      "/repos/#{REPO}/git/commits/#{SHA}" => { 'sha' => SHA, 'tree' => { 'sha' => TREE } },
      "/repos/#{REPO}/git/trees/#{TREE}?recursive=1" => { 'sha' => TREE, 'truncated' => false, 'tree' => entries }
    }.merge(blobs))
  end

  def test_reads_only_workflow_blobs_and_leaves_executable_files_empty
    content = "name: Example\n"
    blob = Digest::SHA1.hexdigest("blob #{content.bytesize}\0" + content)
    client = mock([
      { 'path' => '.github/workflows/ci.yml', 'mode' => '100644', 'type' => 'blob', 'sha' => blob, 'size' => content.bytesize },
      { 'path' => 'evil.sh', 'mode' => '100755', 'type' => 'blob', 'sha' => 'c' * 40, 'size' => 123 }
    ], "/repos/#{REPO}/git/blobs/#{blob}" => { 'sha' => blob, 'size' => content.bytesize, 'encoding' => 'base64', 'content' => Base64.strict_encode64(content) })
    Dir.mktmpdir do |dir|
      output = File.join(dir, 'candidate')
      PolicyInputs::Materializer.new(repo: REPO, sha: SHA, output: output, client: client).run
      assert_equal content, File.read(File.join(output, '.github/workflows/ci.yml'))
      assert_equal '', File.read(File.join(output, 'evil.sh'))
      refute File.executable?(File.join(output, 'evil.sh'))
      refute client.requests.any? { |path| path.end_with?('c' * 40) }
    end
  end

  def test_rejects_symlinks_and_path_traversal
    [
      { 'path' => 'outside', 'mode' => '120000', 'type' => 'blob' },
      { 'path' => '../outside', 'mode' => '100644', 'type' => 'blob' }
    ].each do |entry|
      Dir.mktmpdir do |dir|
        assert_raises(WorkflowPolicy::PolicyError) do
          PolicyInputs::Materializer.new(repo: REPO, sha: SHA, output: File.join(dir, 'candidate'), client: mock([entry])).run
        end
      end
    end
  end
end
