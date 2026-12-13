# frozen_string_literal: true

module Ryac
  module AnalysisPhases
    DYNAMIC_IVAR_METHODS = %i[
      instance_variable_get instance_variable_set
      instance_variable_defined? remove_instance_variable
      instance_variables
    ].freeze

    # Blocks evaluated with another object as self: an ivar inside one
    # belongs to that object, not to the class the text sits in.
    EVAL_BLOCK_METHODS = %i[
      instance_eval instance_exec class_eval class_exec module_eval module_exec
    ].freeze

    ATTR_DECLARATION_METHODS = %i[attr attr_reader attr_writer attr_accessor].freeze

    # What one sigil family's dynamic access forbids renaming. cpaths are
    # whole class families: a computed name reaching an object whose class
    # is known. names keep their spelling everywhere: a literal name,
    # wherever it lands. all: a computed name reaching an object whose class
    # is not known, which could be any bucket.
    DynamicSigilAccess = Struct.new(:cpaths, :names, :all, keyword_init: true)

    IVAR_WRITE_NODES = [
      Prism::InstanceVariableWriteNode,
      Prism::InstanceVariableTargetNode,
      Prism::InstanceVariableOperatorWriteNode,
      Prism::InstanceVariableOrWriteNode,
      Prism::InstanceVariableAndWriteNode
    ].freeze

    def collect_ivar_definitions(prism_root, attr_backed)
      walks_of(prism_root).each_nested do |node, cpath, _singleton, _in_def|
        case node
        when Prism::InstanceVariableReadNode, *IVAR_WRITE_NODES
          # @type var node: Prism::InstanceVariableReadNode | ivar_write_node
          next if attr_backed_ivar?(attr_backed, cpath, node.name)
          @ivar_rename_mapping.add_site(cpath, node.name, node)
        end
      end
    end

    # An attr declared anywhere up the chain backs the ivar in every
    # descendant: a subclass's `@palette = ...` fills the slot the
    # ancestor's `attr_reader :palette` reads. Those sites belong to the
    # attr coordination (which follows the declaring ancestor), not to plain
    # ivar renaming — which would give the subclass its own name for the
    # slot and leave the reader looking at nothing.
    def attr_backed_ivar?(attr_backed, cpath, name)
      backed = false
      @oracle.each_ancestor_cpath(cpath, false) do |ancestor_cpath|
        backed ||= attr_backed.fetch(ancestor_cpath, nil)&.include?(name) || false
      end
      backed || (attr_backed.fetch(cpath, nil)&.include?(name) || false)
    end

    # The attr-backed ivar names per class, closed upward through the
    # program's own classes: an attr declared in D backs the slot in every
    # ancestor of D the program defines, since a write there (`@label_text =
    # ...` in a base class) fills what D's reader reads. Object and the rest
    # of the built-in chain write nothing and are not closed over — they
    # would make every attr back every class's ivar of that name.
    def collect_attr_backed_ivars(prism_root)
      defined = program_class_cpaths(prism_root)

      result = Hash.new { |h, k| h[k] = Set.new } #: Hash[Array[Symbol], Set[Symbol]]
      each_attr_declaration(prism_root, ATTR_DECLARATION_METHODS, require_class_body: false) do |_node, cpath, _singleton, sym|
        result[cpath] << :"@#{sym}"
        @oracle.each_ancestor_cpath(cpath, false) do |ancestor_cpath|
          result[ancestor_cpath] << :"@#{sym}" if defined.include?(ancestor_cpath)
        end
      end
      result
    end

    def scan_dynamic_ivar_access(prism_root)
      apply_dynamic_sigil_access(dynamic_ivar_access(prism_root), @ivar_rename_mapping)
    end

    # Computed once and read twice: the method phase keeps the attrs these
    # accesses reach, the variable phase the ivars. Besides the reflection
    # calls, an ivar inside a block evaluated with another object as self
    # keeps its name everywhere — the text sits in one class, the slot in
    # another.
    def dynamic_ivar_access(prism_root)
      @dynamic_ivar_access ||= begin
        access = dynamic_sigil_access(prism_root, DYNAMIC_IVAR_METHODS)
        walks_of(prism_root).each_nested do |node, _cpath, _singleton, _in_def|
          next unless node.is_a?(Prism::CallNode) && EVAL_BLOCK_METHODS.include?(node.name)

          recv = node.receiver
          next if recv.nil? || recv.is_a?(Prism::SelfNode)

          AstUtils.each_node(node.block) do |inner|
            case inner
            when Prism::InstanceVariableReadNode, *IVAR_WRITE_NODES
              # @type var inner: Prism::InstanceVariableReadNode | ivar_write_node
              access.names << inner.name
            end
          end
        end
        access
      end
    end

    def merge_inherited_ivars
      merge_inherited_sites(@ivar_rename_mapping)
    end

    def reserve_attr_ivar_names(prism_root)
      each_attr_declaration(prism_root, %i[attr_reader attr_accessor]) do |_node, cpath, singleton, sym|
        getter_short = @method_rename_mapping.short_name_for_key([cpath, singleton, sym].freeze)
        next unless getter_short
        @ivar_rename_mapping.reserve_name(cpath, "@#{getter_short}")
      end
    end

    # attr declarations rename along two paths. Path A (method-driven): the
    # getter already got a short name from method renaming, and the backing
    # ivar follows it. Path B (ivar-driven): the getter wasn't renamed, so a
    # name is chosen from the ivar side and the getter (and setter) follow.
    # Phase 1 decides every name, phase 2 applies them — declaration, ivar
    # sites, and accessor call sites — only once all decisions are in.
    def coordinate_attr_renames(prism_root, rename_map, attr_ivar_entries)
      path_a_info, path_b_info = classify_attr_declarations(prism_root)
      return {} unless path_a_info.any? || path_b_info.any?

      path_a_mapping = path_a_info.to_h { |info| [info[:ivar_key], "@#{info[:getter_short]}"] }
      ivar_nodes_by_key = collect_ivar_nodes_by_key(prism_root)
      path_b_mapping, path_b_method_mapping =
        assign_ivar_driven_names(path_b_info, ivar_nodes_by_key, path_a_mapping, rename_map)

      apply_ivar_renames(ivar_nodes_by_key, path_a_mapping.merge(path_b_mapping), attr_ivar_entries)
      apply_accessor_call_renames(path_a_info, path_b_info, path_b_method_mapping, rename_map)
      build_attr_rename_map(path_a_info, path_b_info, path_b_method_mapping)
    end

    private

    # The reflection calls of one sigil family, sorted by what each can
    # reach. Shared by the ivar and cvar scans, which differ only in method
    # table and mapping.
    def dynamic_sigil_access(prism_root, methods)
      access = DynamicSigilAccess.new(cpaths: Set.new, names: Set.new, all: false)
      walks_of(prism_root).each_nested do |node, cpath, _singleton, _in_def|
        next unless node.is_a?(Prism::CallNode) && methods.include?(node.name)

        name = literal_sigil_name(node)
        if name
          access.names << name
          next
        end

        targets = dynamic_access_cpaths(prism_root, node, cpath)
        if targets
          targets.each { |target| access.cpaths.merge(family_cpaths(prism_root, target)) }
        else
          access.all = true
        end
      end
      access
    end

    def apply_dynamic_sigil_access(access, mapping)
      if access.all
        mapping.exclude_all
        return
      end

      access.cpaths.each { |cpath| mapping.exclude_cpath(cpath) }
      access.names.each { |name| mapping.exclude_name(name) }
    end

    # The name a reflection call spells out; nil when it is computed (an
    # interpolation, a variable) or the call names none (instance_variables
    # lists them all).
    def literal_sigil_name(node)
      arg = node.arguments&.arguments&.first
      case arg
      when Prism::SymbolNode, Prism::StringNode
        arg.unescaped.to_sym
      end
    end

    # The classes an access through this receiver can land on: the lexical
    # class for a receiverless or self call, otherwise what inference gives
    # the receiver — nil when that is unknown or names a class the program
    # does not define (an Object could be an instance of any of ours).
    def dynamic_access_cpaths(prism_root, node, cpath)
      recv = node.receiver
      return [cpath] if recv.nil? || recv.is_a?(Prism::SelfNode)

      resolved = @oracle.receiver_cpaths(node)
      return nil unless resolved

      cpaths = resolved.map(&:first)
      cpaths.all? { |c| program_class_cpaths(prism_root).include?(c) } ? cpaths : nil
    end

    # The class with the program-defined classes above and below it: an
    # instance carries the slots every ancestor's methods write, and every
    # descendant's instances run the access written here.
    def family_cpaths(prism_root, cpath)
      family = [cpath]
      classes = program_class_cpaths(prism_root)
      @oracle.each_ancestor_cpath(cpath, false) do |ancestor|
        family << ancestor if ancestor != cpath && classes.include?(ancestor)
      end
      family.concat(program_descendants(prism_root).fetch(cpath, []))
    end

    def program_class_cpaths(prism_root)
      @program_class_cpaths ||= begin
        defined = Set.new #: Set[Array[Symbol]]
        each_constant_event(prism_root) { |kind, _node, cpath, _singleton, _in_def| defined << cpath if kind == :class_def && cpath }
        defined
      end
    end

    def program_descendants(prism_root)
      @program_descendants ||= begin
        classes = program_class_cpaths(prism_root)
        descendants = {} #: Hash[Array[Symbol], Array[Array[Symbol]]]
        classes.each do |cpath|
          @oracle.each_ancestor_cpath(cpath, false) do |ancestor|
            next if ancestor == cpath || !classes.include?(ancestor)

            (descendants[ancestor] ||= []) << cpath
          end
        end
        descendants
      end
    end

    def merge_inherited_sites(mapping)
      cpaths = [] #: Array[Array[Symbol]]
      mapping.each_canonical_cpath { |c| cpaths << c }
      cpaths.each do |cpath|
        @oracle.each_ancestor_cpath(cpath, false) do |ancestor_cpath|
          next if ancestor_cpath == cpath
          mapping.merge_with_ancestor(cpath, ancestor_cpath)
        end
      end
    end

    def classify_attr_declarations(prism_root)
      path_a_info = [] #: Array[attr_info]
      path_b_info = [] #: Array[attr_info]
      each_attr_declaration(prism_root, %i[attr_reader attr_accessor]) do |node, cpath, singleton, sym|
        method_key = [cpath, singleton, sym].freeze
        getter_short = @method_rename_mapping.short_name_for_key(method_key)
        info = {
          cpath: cpath, singleton: singleton, mid: sym,
          accessor: node.name == :attr_accessor,
          loc_key: AstUtils.location_key(node),
          ivar_key: [cpath, :"@#{sym}"],
          method_key: method_key
        }
        if getter_short
          info[:getter_short] = getter_short
          path_a_info << info
        elsif @method_rename_mapping.has_method?(method_key) &&
              @method_rename_mapping.group_keys(method_key) == [method_key]
          # An excluded mid (dynamic dispatch, unresolved call, hidden attr
          # write, ...) was left alone for a reason — the ivar side must not
          # rename it either. A group spanning other keys means the mid's
          # sites are shared with defs this declaration does not cover.
          path_b_info << info
        end
      end
      [path_a_info, path_b_info]
    end

    def collect_ivar_nodes_by_key(prism_root)
      ivar_nodes_by_key = Hash.new { |h, k| h[k] = [] } #: Hash[[Array[Symbol], Symbol], Array[Prism::Node]]
      walks_of(prism_root).each_nested do |node, cpath, _singleton, _in_def|
        case node
        when Prism::InstanceVariableReadNode, *IVAR_WRITE_NODES
          # @type var node: Prism::InstanceVariableReadNode | ivar_write_node
          ivar_nodes_by_key[[cpath, node.name]] << node
        end
      end
      ivar_nodes_by_key
    end

    # Path B: pick a fresh @name whose bare form is free as a method name too,
    # then keep it only when renaming ivar sites plus accessor calls saves
    # more than it costs.
    def assign_ivar_driven_names(path_b_info, ivar_nodes_by_key, path_a_mapping, rename_map)
      path_b_mapping = {} #: Hash[[Array[Symbol], Symbol], String]
      path_b_method_mapping = {} #: Hash[[Array[Symbol], Symbol], Symbol]
      return [path_b_mapping, path_b_method_mapping] if path_b_info.none?

      used_ivar_names = @ivar_rename_mapping.node_mapping.values.to_set
      used_ivar_names.merge(path_a_mapping.values)
      used_method_names = rename_map.values.to_set
      scope_vars = @scope_visible_names
      generator = NameGenerator.new(prefix: "@")

      path_b_info
        .sort_by do |info|
          ivar_name = info[:ivar_key][1]
          count = ivar_nodes_by_key[info[:ivar_key]].size
          -(ivar_name.to_s.size * count)
        end
        .each do |info|
          ivar_key = info[:ivar_key]
          ivar_name = ivar_key[1]
          ivar_count = ivar_nodes_by_key[ivar_key].size
          next if ivar_count == 0
          next if ivar_name.to_s.size <= '@'.size + 1 # sigil + one character is already minimal

          getter_calls = 0
          implicit_scope_ids = [] #: Array[scope_id]
          @method_rename_mapping.each_group_call_site(info[:method_key]) do |_site, scope_id|
            getter_calls += 1
            implicit_scope_ids << scope_id if scope_id
          end

          short_name, method_short = loop do #: [String, Symbol]
            candidate = generator.next_name
            method_candidate = candidate.delete_prefix("@").to_sym

            next if used_ivar_names.include?(candidate)
            next if used_method_names.include?(method_candidate.to_s)
            next if @oracle.method_defined?(info[:cpath], info[:singleton], method_candidate)
            # A bare renamed getter call would parse as the local if a visible
            # local already owns the candidate at an implicit-receiver site.
            next if implicit_scope_ids.any? { |sid| scope_vars[sid].include?(method_candidate.to_s) }

            break [candidate, method_candidate]
          end

          setter_calls = 0
          if info[:accessor]
            setter_calls = @oracle.method_call_count(info[:cpath], info[:singleton], :"#{info[:mid]}=")
          end

          ivar_savings = (ivar_name.to_s.size - short_name.size) * ivar_count
          method_savings = (info[:mid].to_s.size - method_short.to_s.size) * (getter_calls + setter_calls + 1)
          next unless ivar_savings + method_savings > 0

          used_ivar_names << short_name
          used_method_names << method_short.to_s

          path_b_mapping[ivar_key] = short_name
          path_b_method_mapping[ivar_key] = method_short
        end

      [path_b_mapping, path_b_method_mapping]
    end


    # Ivar read/write sites take their attr's name; a subclass's sites follow
    # the ancestor that declared the attr.
    def apply_ivar_renames(ivar_nodes_by_key, combined_mapping, attr_ivar_entries)
      ivar_nodes_by_key.each do |(cpath, ivar_name), nodes_list|
        short = combined_mapping[[cpath, ivar_name]]
        unless short
          @oracle.each_ancestor_cpath(cpath, false) do |ancestor_cpath|
            next if ancestor_cpath == cpath
            short = combined_mapping[[ancestor_cpath, ivar_name]]
            break if short
          end
        end
        next unless short
        nodes_list.each { |n| attr_ivar_entries[AstUtils.location_key(n)] = short }
      end
    end

    def apply_accessor_call_renames(path_a_info, path_b_info, path_b_method_mapping, rename_map)
      path_a_info.each do |info|
        next unless info[:accessor]
        @oracle.each_call_site_key(info[:cpath], info[:singleton], :"#{info[:mid]}=") do |key|
          rename_map[key] = "#{info[:getter_short]}="
        end
      end

      path_b_info.each do |info|
        method_short = path_b_method_mapping[info[:ivar_key]]
        next unless method_short

        # The mapping's group sites, not the oracle's: sites attached by the
        # unresolved-call pass exist only in the mapping, and missing one here
        # would leave it calling the old name.
        @method_rename_mapping.each_group_call_site(info[:method_key]) do |site, _scope_id|
          rename_map[AstUtils.location_key(site)] = method_short.to_s
        end

        next unless info[:accessor]
        @oracle.each_call_site_key(info[:cpath], info[:singleton], :"#{info[:mid]}=") do |key|
          rename_map[key] = "#{method_short}="
        end
      end
    end

    def build_attr_rename_map(path_a_info, path_b_info, path_b_method_mapping)
      # Values are the getter shorts: path A stores Strings, path B Symbols;
      # consumers interpolate, so both work.
      attr_rename_map = {} #: Hash[location_key, Hash[Symbol, untyped]]
      path_a_info.each do |info|
        (attr_rename_map[info[:loc_key]] ||= {})[info[:mid]] = info[:getter_short]
      end
      path_b_info.each do |info|
        method_short = path_b_method_mapping[info[:ivar_key]]
        next unless method_short
        (attr_rename_map[info[:loc_key]] ||= {})[info[:mid]] = method_short
      end
      attr_rename_map
    end

    # attr declarations with meta semantics, one yield per symbol argument.
    # With require_class_body: false, bare attr_* calls anywhere count — the
    # attr-backed scan wants those too, since the methods they define still
    # read the ivar.
    def each_attr_declaration(prism_root, methods, require_class_body: true)
      Nesting.each_meta_call(walks_of(prism_root), methods, loose: !require_class_body) do |node, cpath, singleton|
        AstUtils.symbol_arguments(node).each do |sym|
          yield node, cpath, singleton, sym
        end
      end
    end
  end
end
