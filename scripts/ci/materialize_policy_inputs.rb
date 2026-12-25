# frozen_string_literal: true

# Fetch a PR's exact Git tree as data, not a checkout. On pull_request_target,
# never enable checkout's unsafe fork-code opt-in or execute candidate files.
require_relative 'workflow_policy'
require 'base64'
require 'digest'
require 'fileutils'

module PolicyInputs
  class Materializer
    MAX_ENTRIES = 10_000
    MAX_POLICY_BYTES = 1_048_576
    MAX_TOTAL_POLICY_BYTES = 12 * MAX_POLICY_BYTES

    def initialize(repo:, sha:, output:, fallback_repo: nil, client: WorkflowPolicy::GitHubAPI.new)
      [repo, fallback_repo].compact.each do |name|
        unless name.match?(/\A[A-Za-z0-9-]+\/[A-Za-z0-9_.-]+\z/) && !name.split('/').any? { |p| %w[. ..].include?(p) }
          raise WorkflowPolicy::PolicyError, 'invalid repository name'
        end
      end
      raise WorkflowPolicy::PolicyError, 'invalid commit SHA' unless WorkflowPolicy::SHA.match?(sha)

      @repo, @sha, @output, @fallback_repo, @client = repo, sha, File.expand_path(output), fallback_repo, client
      @bytes = 0
    end

    def run
      raise WorkflowPolicy::PolicyError, 'candidate output already exists' if File.exist?(@output) || File.symlink?(@output)
      commit = find_commit
      tree_sha = commit.dig('tree', 'sha')
      unless commit['sha'] == @sha && tree_sha.is_a?(String) && WorkflowPolicy::SHA.match?(tree_sha)
        raise WorkflowPolicy::PolicyError, 'candidate commit or tree identity did not match'
      end
      response = @client.get("/repos/#{@repo}/git/trees/#{tree_sha}?recursive=1")
      entries = response['tree']
      unless response['sha'] == tree_sha && response['truncated'] == false && entries.is_a?(Array) && entries.length <= MAX_ENTRIES
        raise WorkflowPolicy::PolicyError, 'candidate Git tree is incomplete or oversized'
      end
      Dir.mkdir(@output, 0o700)
      seen = {}
      entries.each do |entry|
        path = entry['path']
        unless path.is_a?(String) && valid_path?(path) && !seen.key?(path)
          raise WorkflowPolicy::PolicyError, 'invalid or duplicate path in candidate Git tree'
        end
        seen[path] = true
        full_path = File.join(@output, path)
        if entry['type'] == 'tree' && entry['mode'] == '040000'
          FileUtils.mkdir_p(full_path)
        elsif entry['type'] == 'blob' && %w[100644 100755].include?(entry['mode'])
          FileUtils.mkdir_p(File.dirname(full_path))
          # The checker only needs regular-file existence for local entrypoints.
          # Candidate program files are placeholders, never fetched or executed.
          content = policy_input?(path) ? fetch_blob(entry) : ''
          File.open(full_path, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |f| f.write(content) }
        else
          raise WorkflowPolicy::PolicyError, 'symlinks, submodules and special files are unsupported in candidate policy inputs'
        end
      end
      puts "Materialized #{entries.length} exact-commit tree entries as policy data only."
    end

    private

    def find_commit
      @client.get("/repos/#{@repo}/git/commits/#{@sha}")
    rescue WorkflowPolicy::PolicyError
      raise if @fallback_repo.nil? || @fallback_repo == @repo

      @repo = @fallback_repo
      @client.get("/repos/#{@repo}/git/commits/#{@sha}")
    end

    def valid_path?(path)
      !path.empty? && !path.match?(/[\\\x00-\x1f\x7f]/) &&
        path.split('/', -1).none? { |part| part.empty? || %w[. ..].include?(part) }
    end

    def policy_input?(path)
      path == '.github/actions-lock.json' ||
        (path.start_with?('.github/workflows/') && path.match?(/\.ya?ml\z/i)) ||
        %w[action.yml action.yaml].include?(File.basename(path))
    end

    def fetch_blob(entry)
      sha = entry['sha']
      size = entry['size']
      unless sha.is_a?(String) && WorkflowPolicy::SHA.match?(sha) && size.is_a?(Integer) && size.between?(0, MAX_POLICY_BYTES)
        raise WorkflowPolicy::PolicyError, 'invalid or oversized policy blob'
      end
      @bytes += size
      raise WorkflowPolicy::PolicyError, 'candidate policy data too large' if @bytes > MAX_TOTAL_POLICY_BYTES

      blob = @client.get("/repos/#{@repo}/git/blobs/#{sha}")
      unless blob['sha'] == sha && blob['encoding'] == 'base64' && blob['size'] == size && blob['content'].is_a?(String)
        raise WorkflowPolicy::PolicyError, 'candidate policy blob identity not verified'
      end
      content = Base64.strict_decode64(blob['content'].delete("\n\r"))
      actual_sha = Digest::SHA1.hexdigest("blob #{content.bytesize}\0" + content)
      unless content.bytesize == size && actual_sha == sha
        raise WorkflowPolicy::PolicyError, 'candidate policy blob hash mismatch'
      end
      content
    rescue ArgumentError
      raise WorkflowPolicy::PolicyError, 'invalid policy blob encoding'
    end
  end

  def self.run(argv)
    options = {}
    OptionParser.new do |parser|
      parser.on('--repo REPOSITORY') { |value| options[:repo] = value }
      parser.on('--sha SHA') { |value| options[:sha] = value }
      parser.on('--output DIRECTORY') { |value| options[:output] = value }
      parser.on('--fallback-repo REPOSITORY') { |value| options[:fallback_repo] = value }
    end.parse!(argv)
    raise WorkflowPolicy::PolicyError, 'expected --repo, --sha and --output' unless %i[repo sha output].all? { |key| options[key] } && argv.empty?

    Materializer.new(**options).run
    0
  rescue WorkflowPolicy::PolicyError, OptionParser::ParseError, SystemCallError, TypeError, KeyError => error
    warn "Candidate policy input materialization failed: #{error.class}"
    1
  end
end

exit PolicyInputs.run(ARGV) if $PROGRAM_NAME == __FILE__
