# frozen_string_literal: true

require_relative '../../test_helper'

class TestLocalScopes < Minitest::Test
  def scopes_for(code)
    Ryac::LocalScopes.new(Prism.parse(code).value)
  end

  def id_of(scopes, kind, index = 0)
    scopes.scopes.select { |scope| scope.kind == kind }.fetch(index).id
  end

  def test_scope_id_at_is_the_innermost_scope_around_the_offset
    code = "def outer\n  [1].each { |v| inner(v) }\n  after\nend\ntop\n"
    scopes = scopes_for(code)

    assert_equal id_of(scopes, :block), scopes.scope_id_at(code.index('inner'))
    assert_equal id_of(scopes, :def), scopes.scope_id_at(code.index('after'))
    assert_equal id_of(scopes, :top), scopes.scope_id_at(code.index('top'))
  end

  # A scope that ended before the offset is not around it, however late it
  # starts: the lookup has to step past every earlier sibling.
  def test_scope_id_at_steps_past_scopes_that_ended_before_the_offset
    code = "def a; x { 1 }; y { 2 }; here; end\ndef b; z { 3 }; end\nthere\n"
    scopes = scopes_for(code)

    assert_equal id_of(scopes, :def, 0), scopes.scope_id_at(code.index('here'))
    assert_equal id_of(scopes, :top), scopes.scope_id_at(code.index('there'))
  end

  # The block in the superclass expression lies inside the class node's
  # bytes but is a child of the scope around the class, not of the class
  # scope — a lookup in the class body must still land on the class.
  def test_scope_id_at_inside_a_class_whose_superclass_holds_a_block
    code = "class K < Struct.new(:a) { def m; end }\n  body\nend\n"
    scopes = scopes_for(code)

    assert_equal id_of(scopes, :class), scopes.scope_id_at(code.index('body'))
  end

  def test_scope_id_at_outside_every_scope
    code = "x = 1\n"
    assert_nil scopes_for(code).scope_id_at(code.bytesize + 10)
  end

  # The definition the index implements, spelled as the scan it replaced:
  # of the scopes whose bytes include the offset, the one starting last,
  # the later-built one on a tie.
  def reference_scope_id_at(scopes, offset)
    best = nil
    scopes.scopes.each do |scope|
      loc = scope.node.location
      next unless loc.start_offset <= offset && offset <= loc.end_offset

      best = scope if best.nil? || loc.start_offset >= best.node.location.start_offset
    end
    best&.id
  end

  def test_scope_id_at_agrees_with_the_definition_at_every_offset
    code = <<~RUBY
      module M
        class K < Struct.new(:a) { def m = a }
          def self.build(x) = new(x)
          def each(&blk)
            [1, 2].each { |v| blk.call(v) { |w| w } }
            f = ->(q) { q.then { _1 } }
            f.(3)
          end
          class << self
            def (tap { 1 }).odd; end
          end
        end
      end
      M::K.build(1).each { |v| p v }
    RUBY
    scopes = scopes_for(code)

    (0..code.bytesize + 1).each do |offset|
      expected = reference_scope_id_at(scopes, offset)
      actual = scopes.scope_id_at(offset)
      # past the program's last byte no scope applies
      if expected.nil?
        assert_nil actual, "offset #{offset}"
      else
        assert_equal expected, actual, "offset #{offset}"
      end
    end
  end
end
