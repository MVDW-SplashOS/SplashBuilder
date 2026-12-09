#!/bin/bash
# Publish the finished build as a system update (config.yml UPDATE SECTION).
# Sourced by run.sh after a successful build, with config.yml parsed into
# $config_* variables; mkupdate.sh does the work.

# parse_yaml.sh keeps the quotes of quoted values ("none")
unquote() {
	local v=$1
	v=${v#\"}
	v=${v%\"}
	printf '%s' "$v"
}

publish_update() {
	local name
	for name in update_publish update_repo update_patches update_keep update_notes \
		update_push_type update_push_sftp_host update_push_sftp_port \
		update_push_sftp_username update_push_sftp_keyfile update_push_sftp_path; do
		printf -v "config_$name" '%s' "$(unquote "$(eval "printf '%s' \"\${config_$name:-}\"")")"
	done
	if [ "${config_update_publish:-false}" != "true" ]; then
		return 0
	fi
	case "${config_build_edition:-}" in
		desktop*) ;;
		*)
			echo_warn "update_publish: only desktop builds are system updates (build_edition is ${config_build_edition}), skipped."
			return 0
			;;
	esac

	local args=(--root "$splash_partition_root" --repo "${config_update_repo:-./updates}"
		--patches "${config_update_patches:-2}" --keep "${config_update_keep:-3}")
	[ -z "${config_update_notes:-}" ] || args+=(--notes "$config_update_notes")

	case "${config_update_push_type:-none}" in
		none) ;;
		sftp)
			local host=${config_update_push_sftp_host:-} user=${config_update_push_sftp_username:-}
			local port=${config_update_push_sftp_port:-22} path=${config_update_push_sftp_path:-}
			if [ -z "$host" ] || [ -z "$user" ] || [ -z "$path" ]; then
				echo_fail "update_push sftp needs host, username and path in config.yml."
				return 1
			fi
			args+=(--upload "sftp://$user@$host:$port/${path#/}")
			[ -z "${config_update_push_sftp_keyfile:-}" ] || args+=(--key "$config_update_push_sftp_keyfile")
			;;
		*)
			echo_fail "update_push type '${config_update_push_type}' is not none or sftp."
			return 1
			;;
	esac

	separator
	echo "Publishing the build as a system update..."
	./mkupdate.sh "${args[@]}"
}
