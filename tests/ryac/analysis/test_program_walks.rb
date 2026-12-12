# frozen_string_literal: true

require_relative '../../test_helper'

class TestProgramWalks < Minitest::Test
  CODE = <<~RUBY
    module M
      class K < Base
        attr_reader :a
        def self.build(x) = new(x)
        class << self
          def helper; [1].each { |v| v }; end
        end
        def (other).odd; end
      end
      class self::Dynamic; def hidden; end; end
    end
    M::K.build(1)
  RUBY

  def setup
    @root = Prism.parse(CODE).value
    @walks = Ryac::ProgramWalks.new(@root)
  end

  def direct_nodes
    nodes = []
    Ryac::AstUtils.each_node(@root) { |node| nodes << node }
    nodes
  end

  def direct_nested
    visits = []
    Ryac::Nesting.each(@root) { |*visit| visits << visit }
    visits
  end

  def replayed_nested(source = @walks)
    visits = []
    source.each_nested { |*visit| visits << visit }
    visits
  end

  # same nodes, same order — compared by identity, which is how the
  # collections key what they learn about a node
  def test_each_node_replays_the_tree_walk
    replayed = []
    @walks.each_node { |node| replayed << node }

    assert_equal direct_nodes.map(&:object_id), replayed.map(&:object_id)
  end

  def test_each_nested_replays_the_nesting_walk_with_its_context
    direct = direct_nested
    replayed = replayed_nested

    assert_equal direct.map { |node, *| node.object_id }, replayed.map { |node, *| node.object_id }
    assert_equal direct.map { |_node, *context| context }, replayed.map { |_node, *context| context }
  end

  # The two walks differ: the nesting walk stays out of a dynamic class
  # path's body and a def's receiver, and the recording must keep that.
  def test_the_two_walks_keep_their_own_node_sets
    hidden = direct_nodes.find { |node| node.is_a?(Prism::DefNode) && node.name == :hidden }
    nested_ids = replayed_nested.map { |node, *| node.object_id }

    refute_nil hidden
    refute_includes nested_ids, hidden.object_id
  end

  def test_a_consumer_leaving_early_does_not_shorten_the_recording
    @walks.each_node { break }
    @walks.each_nested { break }

    count = 0
    @walks.each_node { count += 1 }
    assert_equal direct_nodes.size, count
    assert_equal direct_nested.size, replayed_nested.size
  end

  def test_nesting_iterators_read_a_recording_like_a_tree
    from_tree = []
    Ryac::Nesting.each_method_definition(@root) { |node, key| from_tree << [node.object_id, key] }
    from_walks = []
    Ryac::Nesting.each_method_definition(@walks) { |node, key| from_walks << [node.object_id, key] }
    assert_equal from_tree, from_walks

    names = %i[attr_reader]
    meta_tree = []
    Ryac::Nesting.each_meta_call(@root, names) { |node, cpath, singleton| meta_tree << [node.object_id, cpath, singleton] }
    meta_walks = []
    Ryac::Nesting.each_meta_call(@walks, names) { |node, cpath, singleton| meta_walks << [node.object_id, cpath, singleton] }
    assert_equal meta_tree, meta_walks
    assert_equal 1, meta_walks.size
  end
end
