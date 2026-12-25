# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'minitest/autorun'
require 'tmpdir'
require 'time'
require_relative '../workflow_policy'

class TrustedPolicyWorkflowTest < Minitest::Test
  def setup
    root = File.expand_path('../../..', __dir__)
    # Use the same scalar-preserving YAML parser as the checker. Read data only.
    @workflow = WorkflowPolicy::Checker.new(root: root, client: nil).send(
      :parse_yaml, '.github/workflows/workflow-policy.yml'
    )
    @enforce = @workflow.fetch('jobs').fetch('enforce')
    @publish = @workflow.fetch('jobs').fetch('publish-pr-status')
  end

  def test_only_main_policy_can_set_the_required_context
    target = @workflow.fetch('on').fetch('pull_request_target')
    assert_equal ['main'], target.fetch('branches')
    assert_includes target.fetch('types'), 'edited'
    assert_includes target.fetch('types'), 'synchronize'
    assert_equal ['main'], @workflow.fetch('on').fetch('push').fetch('branches')
    main_pr = "github.event_name == 'pull_request_target' && github.base_ref == 'main' && " \
              "github.event.pull_request.base.repo.full_name == github.repository"
    assert_equal "(#{main_pr}) || (github.event_name != 'pull_request_target' && github.ref == 'refs/heads/main')",
                 @enforce.fetch('if')
    assert_equal "always() && #{main_pr}", @publish.fetch('if')
  end

  def test_trusted_checkout_is_separate_from_head_status
    assert_equal({ 'contents' => 'read' }, @workflow.fetch('permissions'))
    refute @enforce.key?('permissions')
    actions = @enforce.fetch('steps').select { |step| step.key?('uses') }
    assert_equal 1, actions.length
    assert_match(%r{\Aactions/checkout@[0-9a-f]{40}\z}, actions.first['uses'])
    assert_equal({
      'ref' => "${{ github.event_name == 'pull_request_target' && github.event.pull_request.base.sha || github.sha }}",
      'path' => 'trusted', 'persist-credentials' => 'false'
    }, actions.first.fetch('with'))
    assert_equal({ 'statuses' => 'write' }, @publish.fetch('permissions'))
    assert_equal 'enforce', @publish.fetch('needs')
    assert_equal 1, @publish.fetch('steps').size
    step = @publish.fetch('steps').first
    refute step.key?('uses')
    assert_equal '${{ github.event.pull_request.head.sha }}', step.fetch('env').fetch('HEAD_SHA')
    assert_equal '${{ needs.enforce.result }}', step.fetch('env').fetch('POLICY_RESULT')
    assert_includes step.fetch('run'), 'if [[ "$POLICY_RESULT" == success ]]; then'
    assert_includes step.fetch('run'), 'state=failure'
    assert_includes step.fetch('run'), 'repos/$BASE_REPOSITORY/statuses/$HEAD_SHA'
    assert_includes step.fetch('run'), "context='workflow-policy/immutable-pins'"
  end
end

class WorkflowPolicyTest < Minitest::Test
  NOW = Time.iso8601('2026-12-24T12:00:00Z')
  SHA = 'a' * 40
  OTHER_SHA = 'b' * 40
  ANNOTATED_SHA = 'c' * 40
  REPO = 'example/action'
  TAG = 'v1.2.3'
  REF = "#{REPO}@#{SHA}"

  class FakeAPI
    attr_reader :calls

    def initialize(responses)
      @responses = responses
      @calls = []
    end

    def get(path)
      @calls << path
      value = @responses.fetch(path) { raise WorkflowPolicy::PolicyError, 'missing fake API response' }
      raise value if value.is_a?(Exception)

      value
    end
  end

  def setup
    @root = Dir.mktmpdir
    @workflow = '.github/workflows/ci.yml'
    @lock = '.github/actions-lock.json'
    @responses = {
      "/repos/#{REPO}/releases/tags/#{TAG}" => {
        'tag_name' => TAG, 'draft' => false, 'prerelease' => false,
        'published_at' => (NOW - 86_400).iso8601
      },
      "/repos/#{REPO}/git/ref/tags/#{TAG}" => {
        'ref' => "refs/tags/#{TAG}", 'object' => { 'type' => 'commit', 'sha' => SHA }
      }
    }
    write_lock
    write_workflow(REF)
  end

  def teardown
    FileUtils.remove_entry_secure(@root)
  end

  def write(relative, content)
    full_path = File.join(@root, relative)
    FileUtils.mkdir_p(File.dirname(full_path))
    File.write(full_path, content)
  end

  def write_lock(actions = { REF => TAG })
    write(@lock, JSON.generate('version' => 1, 'actions' => actions))
  end

  def write_workflow(uses, path: @workflow)
    write(path, <<~YAML)
      name: Test
      on: push
      jobs:
        check:
          runs-on: ubuntu-latest
          steps:
            - uses: #{uses}
    YAML
  end

  def check(api = FakeAPI.new(@responses))
    WorkflowPolicy::Checker.new(root: @root, client: api, now: NOW).check!
  end

  def assert_denied(pattern)
    error = assert_raises(WorkflowPolicy::PolicyError) { check }
    assert_match(pattern, error.message)
  end

  def test_accepts_release_at_exact_cooldown_boundary
    assert_equal 1, check
  end

  def test_rejects_moving_tag
    write_workflow("#{REPO}@#{TAG}")
    assert_denied(/40-character/)
  end

  def test_rejects_short_sha
    write_workflow("#{REPO}@#{SHA[0, 12]}")
    assert_denied(/40-character/)
  end

  def test_rejects_expression_as_action_reference
    write_workflow('${{ inputs.action }}')
    assert_denied(/40-character/)
  end

  def test_rejects_remote_docker_action
    write_workflow("docker://example/action:latest")
    assert_denied(/Docker/)
  end

  def test_rejects_mutable_reusable_workflow_reference
    write(@workflow, <<~YAML)
      jobs:
        check:
          uses: #{REPO}/.github/workflows/reusable.yml@main
    YAML
    assert_denied(/40-character/)
  end

  def test_accepts_pinned_subdirectory_and_reusable_workflow_with_shared_release
    write(@workflow, <<~YAML)
      jobs:
        check:
          steps:
            - uses: #{REPO}/subpath@#{SHA}
        reusable:
          uses: #{REPO}/.github/workflows/reusable.yml@#{SHA}
    YAML
    api = FakeAPI.new(@responses)
    assert_equal 1, check(api)
    assert_equal 2, api.calls.length
  end

  def test_rejects_release_younger_than_24_hours
    @responses["/repos/#{REPO}/releases/tags/#{TAG}"]['published_at'] = (NOW - 86_399).iso8601
    assert_denied(/24 hours/)
  end

  def test_rejects_future_release
    @responses["/repos/#{REPO}/releases/tags/#{TAG}"]['published_at'] = (NOW + 60).iso8601
    assert_denied(/24 hours/)
  end

  def test_rejects_draft_and_prerelease
    release = @responses["/repos/#{REPO}/releases/tags/#{TAG}"]
    release['draft'] = true
    assert_denied(/published stable release/)
    release['draft'] = false
    release['prerelease'] = true
    assert_denied(/published stable release/)
  end

  def test_rejects_release_without_timestamp
    @responses["/repos/#{REPO}/releases/tags/#{TAG}"].delete('published_at')
    assert_denied(/published_at/)
  end

  def test_rejects_release_tag_that_does_not_match_requested_tag
    @responses["/repos/#{REPO}/releases/tags/#{TAG}"]['tag_name'] = 'v0.1.0'
    assert_denied(/tag_name/)
  end

  def test_rejects_spoofed_or_retargeted_release_commit
    @responses["/repos/#{REPO}/git/ref/tags/#{TAG}"]['object']['sha'] = OTHER_SHA
    assert_denied(/does not resolve to the pinned commit/)
  end

  def test_resolves_annotated_tag_to_exact_commit
    @responses["/repos/#{REPO}/git/ref/tags/#{TAG}"]['object'] = {
      'type' => 'tag', 'sha' => ANNOTATED_SHA
    }
    @responses["/repos/#{REPO}/git/tags/#{ANNOTATED_SHA}"] = {
      'sha' => ANNOTATED_SHA, 'object' => { 'type' => 'commit', 'sha' => SHA }
    }
    assert_equal 1, check
  end

  def test_rejects_annotated_tag_loop
    @responses["/repos/#{REPO}/git/ref/tags/#{TAG}"]['object'] = {
      'type' => 'tag', 'sha' => ANNOTATED_SHA
    }
    @responses["/repos/#{REPO}/git/tags/#{ANNOTATED_SHA}"] = {
      'sha' => ANNOTATED_SHA, 'object' => { 'type' => 'tag', 'sha' => ANNOTATED_SHA }
    }
    assert_denied(/tag chain/)
  end

  def test_rejects_missing_lockfile
    File.delete(File.join(@root, @lock))
    assert_denied(/actions-lock.json/)
  end

  def test_rejects_unlocked_pin
    write_lock({})
    assert_denied(/missing lock entry/)
  end

  def test_rejects_malformed_lockfile
    write(@lock, '{"version":1,')
    assert_denied(/invalid JSON/)
  end

  def test_rejects_duplicate_lock_key
    write(@lock, %({"version":1,"actions":{"#{REF}":"#{TAG}","#{REF}":"v0.0.1"}}))
    assert_denied(/duplicate JSON key/)
  end

  def test_rejects_duplicate_top_level_lock_key
    write(@lock, %({"version":1,"version":1,"actions":{"#{REF}":"#{TAG}"}}))
    assert_denied(/duplicate JSON key/)
  end

  def test_rejects_escaped_duplicate_json_keys
    error = assert_raises(WorkflowPolicy::PolicyError) do
      WorkflowPolicy.parse_json('{"key":1,"k\u0065y":2}')
    end
    assert_match(/duplicate JSON key/, error.message)
  end

  def test_strict_json_decoder_preserves_nested_arrays_and_objects
    assert_equal({ 'nested' => [{ 'value' => true }, nil] },
                 WorkflowPolicy.parse_json('{"nested":[{"value":true},null]}'))
  end

  def test_rejects_case_colliding_lock_keys
    write_lock({ REF => TAG, "Example/action@#{SHA}" => 'v0.0.1' })
    assert_denied(/duplicate lock entry/)
  end

  def test_rejects_malformed_yaml
    write(@workflow, 'jobs: [')
    assert_denied(/invalid YAML/)
  end

  def test_rejects_duplicate_yaml_keys
    write(@workflow, <<~YAML)
      jobs:
        check:
          steps:
            - uses: #{REF}
              uses: #{REPO}@main
    YAML
    assert_denied(/duplicate YAML key/)
  end

  def test_rejects_noncanonical_uses_key_in_case_github_accepts_it
    write(@workflow, <<~YAML)
      jobs:
        check:
          steps:
            - Uses: #{REPO}@main
    YAML
    assert_denied(/canonical YAML key/)
  end

  def test_ignores_uses_as_an_input_name_not_an_action_reference
    write(@workflow, <<~YAML)
      jobs:
        check:
          steps:
            - uses: #{REF}
              with:
                uses: just-an-input-value
    YAML
    assert_equal 1, check
  end

  def test_rejects_workflow_steps_with_competing_casing
    write(@workflow, <<~YAML)
      jobs:
        check:
          steps:
            - uses: #{REF}
          Steps:
            - uses: #{REPO}@main
    YAML
    assert_denied(/canonical YAML key/)
  end

  def test_rejects_noninteger_lock_schema_version
    write(@lock, JSON.generate('version' => 1.0, 'actions' => { REF => TAG }))
    assert_denied(/version: 1/)
  end

  def test_rejects_yaml_aliases
    write(@workflow, <<~YAML)
      jobs:
        check:
          steps:
            - uses: &reference #{REF}
            - uses: *reference
    YAML
    assert_denied(/YAML anchors and aliases/)
  end

  def test_local_workflow_is_checked_without_network
    write(@workflow, <<~YAML)
      jobs:
        reusable:
          uses: ./.github/workflows/reusable.yml
    YAML
    write('.github/workflows/reusable.yml', <<~YAML)
      on: workflow_call
      jobs:
        local:
          steps:
            - run: echo test
    YAML
    write_lock({})
    assert_equal 0, check
  end

  def test_local_composite_actions_have_their_external_references_checked
    write_workflow('./.github/actions/local')
    write('.github/actions/local/action.yml', <<~YAML)
      name: Local
      runs:
        using: composite
        steps:
          - uses: #{REPO}@main
    YAML
    assert_denied(/40-character/)
  end

  def test_pinned_local_composite_action_passes
    write_workflow('./.github/actions/local')
    write('.github/actions/local/action.yml', <<~YAML)
      name: Local
      runs:
        using: composite
        steps:
          - uses: #{REF}
    YAML
    assert_equal 1, check
  end

  def test_local_path_traversal_is_rejected
    write_workflow('./../external')
    assert_denied(/unsafe local path/)
  end

  def test_symlinked_workflow_is_rejected
    File.delete(File.join(@root, @workflow))
    File.symlink('/etc/hosts', File.join(@root, @workflow))
    assert_denied(/symlink/)
  end

  def test_symlinked_local_action_directory_is_rejected
    write_workflow('./.github/actions/local')
    FileUtils.mkdir_p(File.join(@root, '.github/actions'))
    File.symlink('/etc', File.join(@root, '.github/actions/local'))
    assert_denied(/symlink/)
  end

  def test_missing_local_action_metadata_is_rejected
    write_workflow('./.github/actions/local')
    FileUtils.mkdir_p(File.join(@root, '.github/actions/local'))
    assert_denied(/action.yml/)
  end

  def test_api_errors_fail_closed
    @responses["/repos/#{REPO}/releases/tags/#{TAG}"] = WorkflowPolicy::PolicyError.new('GitHub API HTTP 403')
    assert_denied(/GitHub API HTTP 403/)
  end

  def test_invalid_api_metadata_fails_closed
    @responses["/repos/#{REPO}/git/ref/tags/#{TAG}"] = { 'object' => 'bad' }
    assert_denied(/tag ref/)
  end

  def test_no_workflows_is_rejected
    File.delete(File.join(@root, @workflow))
    assert_denied(/no workflow/)
  end
end
