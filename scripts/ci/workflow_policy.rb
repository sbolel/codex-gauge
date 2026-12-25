# frozen_string_literal: true

# Read candidate workflow files as data. Never load, require, or execute code
# from the candidate checkout. Run this script from a trusted base revision
# when validating a pull request.
require 'json'
require 'net/http'
require 'openssl'
require 'optparse'
require 'psych'
require 'time'
require 'uri'

module WorkflowPolicy
  class PolicyError < StandardError; end

  COOLDOWN_SECONDS = 24 * 60 * 60
  MAX_CONFIG_BYTES = 1_048_576
  MAX_API_BYTES = 4 * 1_048_576
  SHA = /\A[0-9a-f]{40}\z/
  OWNER_REPO = '[A-Za-z0-9-]+/[A-Za-z0-9_.-]+'
  LOCK_KEY = /\A(#{OWNER_REPO})@([0-9a-f]{40})\z/
  EXTERNAL_REF = /\A(#{OWNER_REPO})(?:\/[A-Za-z0-9_.-]+)*@([0-9a-f]{40})\z/
  TAG = /\A[A-Za-z0-9][A-Za-z0-9._\/-]{0,255}\z/
  WORKFLOW_EXT = /\.ya?ml\z/i

  # Older JSON gems honor object_class's []= method. Newer versions may
  # bypass it entirely, so also use the explicit duplicate-key option.
  # Run a capability check rather than assuming either API is supported.
  class UniqueObject
    attr_reader :entries

    def initialize
      @entries = {}
    end

    def []=(key, value)
      raise PolicyError, 'duplicate JSON key in policy input' if @entries.key?(key)

      @entries[key] = value
    end
  end

  def self.normalize_json(value)
    case value
    when UniqueObject
      value.entries.transform_values { |item| normalize_json(item) }
    when Array
      value.map { |item| normalize_json(item) }
    else
      value
    end
  end

  def self.decode_json(text)
    normalize_json(JSON.parse(text, object_class: UniqueObject, allow_duplicate_key: false))
  rescue JSON::ParserError => error
    # Newer JSON gems raise ParserError on duplicated object keys. Never
    # include parser-provided details, which can contain input or secrets.
    raise PolicyError, 'duplicate JSON key in policy input' if error.message.match?(/duplicate.*key/i)

    raise
  end

  def self.verify_strict_json_parser!
    return if @strict_json_verified

    # The unknown-option behavior differs across Ruby releases. Verify that
    # the installed parser actually rejects a decoded-key collision.
    begin
      decode_json('{"outer":{"key":1,"k\u0065y":2}}')
    rescue PolicyError
      @strict_json_verified = true
      return
    end
    raise PolicyError, 'installed JSON parser cannot reliably reject duplicate JSON keys'
  end

  def self.parse_json(text)
    verify_strict_json_parser!
    decode_json(text)
  end

  class GitHubAPI
    def initialize(token: ENV['GITHUB_TOKEN'])
      @token = token
    end

    def get(path)
      uri = URI("https://api.github.com#{path}")
      request = Net::HTTP::Get.new(uri)
      request['Accept'] = 'application/vnd.github+json'
      request['X-GitHub-Api-Version'] = '2022-11-28'
      request['User-Agent'] = 'codex-quota-workflow-policy'
      request['Authorization'] = "Bearer #{@token}" unless @token.nil? || @token.empty?
      body = +''
      Net::HTTP.start(uri.hostname, uri.port, use_ssl: true, verify_mode: OpenSSL::SSL::VERIFY_PEER,
                      open_timeout: 10, read_timeout: 20) do |http|
        http.request(request) do |response|
          # Do not redirect: never pass a credential to an unverified host.
          raise PolicyError, "GitHub API HTTP #{response.code} for #{path}" unless response.code == '200'

          response.read_body do |chunk|
            body << chunk
            raise PolicyError, "GitHub API response too large for #{path}" if body.bytesize > MAX_API_BYTES
          end
        end
      end
      WorkflowPolicy.parse_json(body)
    rescue JSON::ParserError
      raise PolicyError, "invalid GitHub API JSON for #{path}"
    rescue PolicyError
      raise
    rescue StandardError => error
      # Avoid including exception details, request headers, or response bodies.
      raise PolicyError, "GitHub API request failed (#{error.class}) for #{path}"
    end
  end

  class Checker
    def initialize(root:, client: GitHubAPI.new, now: Time.now.utc)
      @root = File.realpath(root)
      @client = client
      @now = now
      @verified = {}
      @local_actions = {}
      @active_actions = {}
    rescue SystemCallError
      raise PolicyError, 'candidate checkout root is not accessible'
    end

    def check!
      @lock = parse_lock
      workflows = list_workflows('.github/workflows')
      raise PolicyError, 'no workflow YAML files found in candidate checkout' if workflows.empty?

      workflows.each { |path| scan_workflow(path) }
      @verified.length
    end

    private

    # All paths are obtained from the candidate, so reject symlinks at every
    # component before reading and do not allow path traversal.
    def relative_parts(path)
      parts = path.split('/', -1)
      if parts.empty? || parts.any? { |part| part.empty? || %w[. ..].include?(part) ||
                                            part.match?(/[\\\x00-\x1f\x7f]/) }
        raise PolicyError, "unsafe local path #{path.inspect}"
      end

      parts
    end

    def safe_path(path, expected: nil)
      current = @root
      relative_parts(path).each do |part|
        current = File.join(current, part)
        stat = File.lstat(current)
        raise PolicyError, "symlink is not allowed in policy inputs: #{path.inspect}" if stat.symlink?
      end
      stat = File.lstat(current)
      if expected == :file && !stat.file?
        raise PolicyError, "expected a regular file: #{path.inspect}"
      elsif expected == :directory && !stat.directory?
        raise PolicyError, "expected a directory: #{path.inspect}"
      end

      current
    rescue SystemCallError
      raise PolicyError, "missing or inaccessible policy path: #{path.inspect}"
    end

    def read_config(path)
      full_path = safe_path(path, expected: :file)
      raise PolicyError, "policy file too large: #{path.inspect}" if File.size(full_path) > MAX_CONFIG_BYTES

      text = File.binread(full_path, MAX_CONFIG_BYTES + 1).force_encoding(Encoding::UTF_8)
      if text.bytesize > MAX_CONFIG_BYTES || !text.valid_encoding?
        raise PolicyError, "invalid or oversized UTF-8 policy file: #{path.inspect}"
      end

      text
    rescue SystemCallError
      raise PolicyError, "cannot read policy file: #{path.inspect}"
    end

    def list_workflows(relative)
      directory = safe_path(relative, expected: :directory)
      Dir.children(directory).sort.flat_map do |entry|
        child = "#{relative}/#{entry}"
        full_path = safe_path(child)
        stat = File.lstat(full_path)
        if stat.directory?
          list_workflows(child)
        elsif stat.file? && WORKFLOW_EXT.match?(entry)
          [child]
        else
          []
        end
      end
    end

    def parse_lock
      path = '.github/actions-lock.json'
      document = WorkflowPolicy.parse_json(read_config(path))
      unless document.is_a?(Hash) && document.keys.sort == %w[actions version] &&
             document['version'].is_a?(Integer) && document['version'] == 1 && document['actions'].is_a?(Hash)
        raise PolicyError, 'action lock must contain version: 1 and an actions object'
      end
      document['actions'].each_with_object({}) do |(key, tag), result|
        match = LOCK_KEY.match(key)
        unless match && valid_repo?(match[1]) && tag.is_a?(String) && TAG.match?(tag) &&
               !tag.split('/', -1).any? { |part| part.empty? || %w[. ..].include?(part) }
          raise PolicyError, 'invalid lock entry: expected owner/repo@40-character SHA mapped to release tag'
        end
        normalized = "#{match[1].downcase}@#{match[2]}"
        raise PolicyError, 'duplicate lock entry after repository normalization' if result.key?(normalized)

        result[normalized] = tag
      end
    rescue JSON::ParserError
      raise PolicyError, 'invalid JSON in .github/actions-lock.json'
    end

    # Psych's AST avoids YAML 1.1 coercion (e.g. "on" becomes true)
    # and never instantiates objects. Reject aliases/merge keys, duplicate keys,
    # and explicit tags rather than relying on ambiguous parser semantics.
    def parse_yaml(path)
      stream = Psych.parse_stream(read_config(path))
      unless stream.children.length == 1 && stream.children.first.children.length == 1
        raise PolicyError, "expected one YAML document in #{path.inspect}"
      end

      node_to_data(stream.children.first.children.first, path)
    rescue Psych::Exception
      raise PolicyError, "invalid YAML in #{path.inspect}"
    end

    def node_to_data(node, path, depth = 0)
      raise PolicyError, "YAML nesting too deep in #{path.inspect}" if depth > 128
      if node.is_a?(Psych::Nodes::Alias) || (node.respond_to?(:anchor) && node.anchor)
        raise PolicyError, "YAML anchors and aliases are not permitted in #{path.inspect}"
      end
      if node.respond_to?(:tag) && node.tag
        raise PolicyError, "explicit YAML tags are not permitted in #{path.inspect}"
      end

      case node
      when Psych::Nodes::Mapping
        node.children.each_slice(2).each_with_object({}) do |(key_node, value_node), result|
          key = node_to_data(key_node, path, depth + 1)
          unless key.is_a?(String) && key != '<<'
            raise PolicyError, "non-string YAML keys and merge keys are not permitted in #{path.inspect}"
          end
          raise PolicyError, "duplicate YAML key in #{path.inspect}" if result.key?(key)

          result[key] = node_to_data(value_node, path, depth + 1)
        end
      when Psych::Nodes::Sequence
        node.children.map { |child| node_to_data(child, path, depth + 1) }
      when Psych::Nodes::Scalar
        node.value
      else
        raise PolicyError, "unsupported YAML node in #{path.inspect}"
      end
    end

    def object!(value, location)
      raise PolicyError, "expected mapping at #{location}" unless value.is_a?(Hash)

      value
    end

    # GitHub may treat schema keys case-insensitively. Reject noncanonical
    # casing for keys that determine executable references, without treating
    # similarly named inputs or environment variables as action references.
    def canonical_keys!(mapping, keys, location)
      mapping.each_key do |key|
        if keys.any? { |canonical| key.casecmp(canonical).zero? && key != canonical }
          raise PolicyError, "noncanonical YAML key at #{location}"
        end
      end
    end

    def scan_workflow(path)
      data = object!(parse_yaml(path), path.inspect)
      canonical_keys!(data, %w[jobs], path.inspect)
      jobs = object!(data['jobs'], "#{path.inspect}: jobs")
      raise PolicyError, "workflow has no jobs: #{path.inspect}" if jobs.empty?

      jobs.each do |job_id, job|
        location = "#{path.inspect}: job #{job_id.inspect}"
        object!(job, location)
        canonical_keys!(job, %w[uses steps], location)
        if job.key?('uses')
          check_ref(job['uses'], location, reusable: true)
        end
        scan_steps(job['steps'], location) if job.key?('steps')
      end
    end

    def scan_steps(steps, location)
      raise PolicyError, "expected list of steps at #{location}" unless steps.is_a?(Array)

      steps.each_with_index do |step, index|
        step_location = "#{location}: step #{index + 1}"
        object!(step, step_location)
        canonical_keys!(step, %w[uses], step_location)
        check_ref(step['uses'], step_location) if step.key?('uses')
      end
    end

    def valid_repo?(repo)
      repo.split('/').none? { |part| %w[. ..].include?(part) }
    end

    def check_ref(ref, location, reusable: false)
      if ref.is_a?(String) && ref.start_with?('./')
        check_local(ref.delete_prefix('./'), location, reusable: reusable)
        return
      end
      if ref.is_a?(String) && ref.start_with?('docker://')
        raise PolicyError, "Docker action references cannot satisfy the release/SHA policy at #{location}"
      end
      match = ref.is_a?(String) && EXTERNAL_REF.match(ref)
      if !match || !valid_repo?(match[1])
        raise PolicyError, "external action or reusable workflow must use a full lowercase 40-character commit SHA at #{location}"
      end
      repo, sha = match.captures
      path = ref.split('@', 2).first.split('/').drop(2)
      if path.any? { |part| %w[. ..].include?(part) }
        raise PolicyError, "unsafe external action subpath at #{location}"
      end
      if reusable && (path.length != 3 || path[0, 2] != %w[.github workflows] || !WORKFLOW_EXT.match?(path.last))
        raise PolicyError, "external reusable workflow must reference .github/workflows/<file>.yml at #{location}"
      end

      key = "#{repo.downcase}@#{sha}"
      tag = @lock[key]
      raise PolicyError, "missing lock entry for #{key} at #{location}" unless tag
      return if @verified[key]

      verify_release(repo.downcase, sha, tag)
      @verified[key] = true
    end

    def check_local(path, location, reusable:)
      parts = relative_parts(path)
      if reusable
        if parts.length != 3 || parts[0, 2] != %w[.github workflows] || !WORKFLOW_EXT.match?(parts.last)
          raise PolicyError, "local reusable workflow must reference .github/workflows/<file>.yml at #{location}"
        end

        # Every workflow file is scanned independently by check!.
        safe_path(path, expected: :file)
        return
      end

      safe_path(path, expected: :directory)
      return if @local_actions[path]
      raise PolicyError, "recursive composite action reference: #{path.inspect}" if @active_actions[path]

      @active_actions[path] = true
      metadata = %w[action.yml action.yaml].map { |name| "#{path}/#{name}" }.select do |candidate|
        # lstat detects even dangling symlinks, which safe_path then rejects.
        begin
          File.lstat(File.join(@root, candidate))
          true
        rescue Errno::ENOENT
          false
        end
      end
      unless metadata.length == 1
        raise PolicyError, "local action must contain exactly one action.yml or action.yaml: #{path.inspect}"
      end

      data = object!(parse_yaml(metadata.first), metadata.first.inspect)
      canonical_keys!(data, %w[runs], metadata.first.inspect)
      runs = object!(data['runs'], "#{metadata.first.inspect}: runs")
      canonical_keys!(runs, %w[using steps image], metadata.first.inspect)
      case runs['using']
      when 'composite'
        scan_steps(runs['steps'], metadata.first.inspect)
      when /\Anode\d+\z/
        # Local JavaScript actions are pinned by the candidate repository commit.
      when 'docker'
        # A remote image is another external executable dependency and cannot
        # satisfy this action's commit-SHA/release lock.
        image = runs['image']
        unless image.is_a?(String) && !image.start_with?('docker://') && File.basename(image) == 'Dockerfile'
          raise PolicyError, "local Docker action must reference a local Dockerfile: #{metadata.first.inspect}"
        end
        safe_path("#{path}/#{image}", expected: :file)
      else
        raise PolicyError, "unsupported local action runtime in #{metadata.first.inspect}"
      end
      @local_actions[path] = true
      @active_actions.delete(path)
    end

    def verify_release(repo, sha, tag)
      base = "/repos/#{repo}"
      encoded_tag = URI.encode_www_form_component(tag)
      release = @client.get("#{base}/releases/tags/#{encoded_tag}")
      unless release.is_a?(Hash) && release['tag_name'] == tag
        raise PolicyError, "upstream release tag_name does not match #{repo} #{tag.inspect}"
      end
      unless release['draft'] == false && release['prerelease'] == false
        raise PolicyError, "upstream version is not a published stable release: #{repo} #{tag.inspect}"
      end
      published_at = release['published_at']
      begin
        raise ArgumentError unless published_at.is_a?(String)

        published = Time.iso8601(published_at)
      rescue ArgumentError
        raise PolicyError, "missing or invalid published_at for #{repo} #{tag.inspect}"
      end
      if (@now - published) < COOLDOWN_SECONDS
        raise PolicyError, "upstream release must be published for at least 24 hours: #{repo} #{tag.inspect}"
      end

      reference = @client.get("#{base}/git/ref/tags/#{encoded_tag}")
      unless reference.is_a?(Hash) && reference['ref'] == "refs/tags/#{tag}"
        raise PolicyError, "invalid upstream tag ref for #{repo} #{tag.inspect}"
      end
      commit = resolve_commit(base, reference['object'])
      unless commit == sha
        raise PolicyError, "#{repo} #{tag.inspect} does not resolve to the pinned commit #{sha}"
      end
    end

    def resolve_commit(base, object)
      seen = {}
      loop do
        unless object.is_a?(Hash) && object['sha'].is_a?(String) && SHA.match?(object['sha'])
          raise PolicyError, "invalid upstream tag object for #{base}"
        end
        sha = object['sha']
        return sha if object['type'] == 'commit'
        unless object['type'] == 'tag' && !seen[sha] && seen.length < 8
          raise PolicyError, "invalid or recursive upstream tag chain for #{base}"
        end

        seen[sha] = true
        annotated = @client.get("#{base}/git/tags/#{sha}")
        unless annotated.is_a?(Hash) && annotated['sha'] == sha
          raise PolicyError, "invalid annotated tag response for #{base}"
        end
        object = annotated['object']
      end
    end
  end

  def self.run(argv)
    options = { root: Dir.pwd }
    OptionParser.new do |parser|
      parser.banner = 'Usage: ruby scripts/ci/workflow_policy.rb [--root CANDIDATE_CHECKOUT]'
      parser.on('--root PATH', 'Candidate repository checkout to inspect') { |path| options[:root] = path }
    end.parse!(argv)
    raise PolicyError, 'unexpected policy arguments' unless argv.empty?

    count = Checker.new(root: options[:root]).check!
    puts "Workflow policy passed: #{count} distinct external action/reusable workflow pins have verified releases at least 24 hours old."
    0
  rescue PolicyError, OptionParser::ParseError => error
    warn "Workflow policy failed: #{error.message}"
    1
  rescue SystemCallError, SystemStackError => error
    warn "Workflow policy failed: #{error.class}"
    1
  end
end

exit WorkflowPolicy.run(ARGV) if $PROGRAM_NAME == __FILE__
