# frozen_string_literal: true

module Ryac
  # The whole-program walks of one analysis, taken once and replayed.
  #
  # The collections ask some forty questions of the program, and each used
  # to answer its own by walking the tree again — every visit building the
  # node's child array anew. The tree does not change while it is analyzed,
  # so the two walks the collections share are recorded here: a replay
  # yields the same nodes in the same order with the same nesting context,
  # and costs a pass over an array.
  #
  # A walk is recorded in full before anything is replayed from it: a
  # consumer that leaves its block early must not leave the next one a
  # short recording.
  class ProgramWalks
    def initialize(root)
      @root = root
    end

    # AstUtils.each_node over the program.
    def each_node(&block)
      (@nodes ||= record_nodes).each(&block)
    end

    # Nesting.each over the program.
    def each_nested
      nodes, cpaths, singletons, in_defs = (@nested ||= record_nested)
      nodes.each_with_index do |node, at|
        yield node, cpaths[at], singletons[at], in_defs[at]
      end
    end

    private

    def record_nodes
      nodes = [] #: Array[Prism::Node]
      AstUtils.each_node(@root) { |node| nodes << node }
      nodes
    end

    # Parallel arrays rather than one tuple per node: the context is three
    # values a consumer mostly ignores, and a tuple each would put back
    # the per-node allocation the recording exists to drop.
    def record_nested
      nodes = [] #: Array[Prism::Node]
      cpaths = [] #: Array[Array[Symbol]]
      singletons = [] #: Array[bool]
      in_defs = [] #: Array[bool]
      Nesting.each(@root) do |node, cpath, singleton, in_def|
        nodes << node
        cpaths << cpath
        singletons << singleton
        in_defs << in_def
      end
      [nodes, cpaths, singletons, in_defs]
    end
  end

  module AnalysisPhases
    private

    # The recorded walks of a program root. Every collection reads the
    # whole program through here, which is what makes the tree walked once
    # per kind of walk instead of once per collection. Prism nodes are
    # hash keys by identity, so the table is keyed by the tree itself.
    def walks_of(prism_root)
      @program_walks ||= {} #: Hash[Prism::Node, ProgramWalks]
      @program_walks[prism_root] ||= ProgramWalks.new(prism_root)
    end
  end
end
