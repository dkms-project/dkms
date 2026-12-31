#!/bin/bash
# Test that dkms works properly
set -eu

# Change the to base directory
cd "$(dirname -- "$0")"

# To use a specific kernel version, use the environment variable KERNEL_VER
UNAME_R="$(uname -r)"
KERNEL_VER="${KERNEL_VER:-${UNAME_R}}"
KERNEL_ARCH="$(uname -m)"
echo "Using kernel ${KERNEL_VER}/${KERNEL_ARCH}"

# debconf can trigger at random points, in the testing process. Where a bunch of
# the frontends cannot work in our CI. Just opt for the noninteractive one.
export DEBIAN_FRONTEND=noninteractive

# Avoid output variations due to parallelism
export parallel_jobs=1

tmpdir=
tmpdir_cleanup()
{
    rm -rf "${tmpdir:?}"
}
trap tmpdir_cleanup EXIT
tmpdir=$(mktemp -d)
[[ -d ${tmpdir} ]] || exit 1

# Temporary files, directories, and modules created during tests
TEST_MODULES=(
    "dkms_test"
    "dkms_dependencies_test"
    "dkms_dependencies_rebuild_test"
    "dkms_invalid_scan_test"
    "dkms_circular_dependencies_test"
    "dkms_replace_test"
    "dkms_partial_test"
    "dkms_noautoinstall_test"
    "dkms_failing_test"
    "dkms_failing_dependencies_test"
    "dkms_dependencies_on_noautoinstall_test"
    "dkms_multiver_test"
    "dkms_rename_test"
    "dkms_nover_test"
    "dkms_emptyver_test"
    "dkms_nover_update_test"
    "dkms_nover_update_test_other"
    "dkms_conf_test"
    "dkms_duplicate_test"
    "dkms_duplicate_built_test"
    "dkms_duplicate_dest_test"
    "dkms_patches_test"
    "dkms_scripts_test"
    "dkms_noisy_test"
    "dkms_crlf_test"
    "dkms_deprecated_test"
    "dkms_build_exclusive_test"
    "dkms_build_exclusive_dependencies_test"
    "dkms_per_module_config_test"
    "dkms_per_module_kernel_version_test"
    "dkms_per_module_config_exclusive_test"
)
TEST_TMPDIRS=(
    "${tmpdir}/dkms_test_dir_${KERNEL_VER}/"
    "/etc/dkms/dkms_patches_test/"
    "/etc/dkms/dkms_scripts_test/"
)
TEST_TMPFILES=(
    "${tmpdir}/dkms_test_private_key"
    "${tmpdir}/dkms_test_certificate"
    "${tmpdir}/dkms_test_kconfig"
    "${tmpdir}/dkms_test_sign_file"
    "${tmpdir}/dkms_test_pin"
    "${tmpdir}/dkms_test_pin_used"
    "/etc/dkms/framework.conf.d/dkms_test_framework.conf"
    "/etc/dkms/no-autoinstall"
    "test_cmd_output.log"
    "test_cmd_stdout.log"
    "test_cmd_stderr.log"
    "test_cmd_expected_output.log"
)

# Reportedly in some cases the entries in the modinfo output are ordered
# differently. Fetch whatever we need and sort them.
modinfo_quad() {
    modinfo "$1" | grep -E "^description:|^filename:|^license:|^version:" | sort
}

SIGNING_MESSAGE=""
declare -i NO_SIGNING_TOOL
if [[ $# = 1 ]] && [[ $1 = "--no-signing-tool" ]]; then
    echo 'Ignore signing tool errors'
    NO_SIGNING_TOOL=1
else
    NO_SIGNING_TOOL=0
fi

# Some helpers
dkms_status_grep_dkms_module() {
    local module_name="$1"
    (dkms status | grep "^${module_name}/") || true
}

clean_dkms_env() {
    local found_module
    local module
    local version
    local dir
    local file

    for module in "${TEST_MODULES[@]}"; do
        found_module=$(dkms_status_grep_dkms_module "${module}")
        if [[ $found_module ]] ; then
            for version in 1.0 2.0 3.0; do
                [[ ! -d "/var/lib/dkms/${module}/${version}" ]] || dkms remove "${module}/${version}" >/dev/null || true
            done
        fi
        rm -rf "/var/lib/dkms/${module}/"
        rm -f "/lib/modules/${KERNEL_VER}/${expected_dest_loc}/${module}.ko${mod_compression_ext}"
        rm -f "/lib/modules/${KERNEL_VER}/kernel/extra/${module}.ko${mod_compression_ext}"
        for version in 1.0 2.0 3.0; do
            rm -rf "/usr/src/${module}-${version}"
        done
    done
    for dir in "${TEST_TMPDIRS[@]}"; do
        rm -rf "$dir"
    done
    for file in "${TEST_TMPFILES[@]}"; do
        rm -f "$file"
    done
}

check_no_dkms_test() {
    local found_module

    for module in "${TEST_MODULES[@]}"; do
        found_module=$(dkms_status_grep_dkms_module "${module}")
        if [[ $found_module ]] ; then
            echo >&2 "Error: module ${module} is still in DKMS tree"
            exit 1
        fi
        if [[ -d "/var/lib/dkms/${module}" ]]; then
            echo >&2 "Error: directory /var/lib/dkms/${module} still exists"
            exit 1
        fi
        if [[ -f "/lib/modules/${KERNEL_VER}/${expected_dest_loc}/${module}.ko${mod_compression_ext}" ]]; then
            echo >&2 "Error: file /lib/modules/${KERNEL_VER}/${expected_dest_loc}/${module}.ko${mod_compression_ext} still exists"
            exit 1
        fi
    done
    for dir in "${TEST_TMPDIRS[@]}"; do
        if [[ -d "$dir" ]]; then
            echo >&2 "Error: directory ${dir} still exists"
            exit 1
        fi
    done
    for file in "${TEST_TMPFILES[@]}"; do
        if [[ -f "$file" ]]; then
            echo >&2 "Error: file ${file} still exists"
            exit 1
        fi
    done
}

cert_serial() {
    local ver
    ver=$(openssl version)
    # Some systems in CI test are still using ancient versions of openssl program.
    if [[ "$ver" = "OpenSSL 1.0."* ]] || [[ "$ver" = "OpenSSL 0."* ]]; then
        openssl x509 -text -inform DER -in "$1" -noout | grep -A 1 'X509v3 Subject Key Identifier' | tail -n 1 | tr '[:lower:]' '[:upper:]' | tr -d ' :'
    else
        openssl x509 -serial -inform DER -in "$1" -noout | tr '[:lower:]' '[:upper:]' | sed 's/^SERIAL=//'
    fi
}

set_signing_message() {
    # $1: module name
    # $2: module version
    # $3: module file name if not the same as $1
    if (( NO_SIGNING_TOOL == 0 )); then
        SIGNING_MESSAGE="
Signing module /var/lib/dkms/$1/$2/build/${3:-$1}.ko"
    fi
}

run_status_with_expected_output() {
    local module=$1

    cat > test_cmd_expected_output.log
    dkms_status_grep_dkms_module "${module}" > test_cmd_output.log 2>&1
    if ! diff -U3 test_cmd_expected_output.log test_cmd_output.log ; then
        echo >&2 "Error: unexpected output from: dkms_status_grep_dkms_module for ${module}"
        return 1
    fi
    rm test_cmd_expected_output.log test_cmd_output.log
}

generalize_expected_output() {
    local output_log=$1

    # Normalize temporary directories
    sed -i "s|/\(\.tmp_${KERNEL_ARCH}\)_....../|/\1_XXXXXX/|g" "${output_log}"
    # On Red Hat and SUSE based distributions, weak-modules is executed. Drop it from the output, to be more generic
    sed -i '/^Adding linked weak modules.*$/d' "${output_log}"
    sed -i '/^Removing linked weak modules.*$/d' "${output_log}"
    # depmod reports the symbols of the dependency missing in the forced build only when System.map is available
    sed -i '/^depmod: WARNING: .* needs unknown symbol dkms_test_exported_function$/d' "${output_log}"
    # If only depmod is run, there is no module name to keep the progress dots away
    sed -i 's/^\(Running depmod\.\.\.\)\.* done\.$/\1 done./' "${output_log}"
    # Signing related output. Drop it from the output, to be more generic
    if (( NO_SIGNING_TOOL == 0 )); then
        sed -i '/^EFI variables are not supported on this system/d' "${output_log}"
        sed -i '/^\/sys\/firmware\/efi\/efivars not found, aborting./d' "${output_log}"
        sed -i '/^Certificate or key are missing, generating them using update-secureboot-policy...$/d' "${output_log}"
        sed -i '/^Certificate or key are missing, generating self signed certificate for MOK...$/d' "${output_log}"
        # Depends on the machine. It has its own test.
        sed -i '/^This certificate is not enrolled\. /,/^mokutil --import /d' "${output_log}"
    else
        sed -i "/^Binary .* not found, modules won't be signed$/d" "${output_log}"
        # Uncomment the following line to run this script with --no-signing-tool on platforms where the sign-file tool exists
        # sed -i '/^Signing module \/var\/lib\/dkms\/dkms_test\/1.0\/build\/dkms_test.ko$/d' "${output_log}"
    fi
    # OpenSSL non-critical errors while signing. Remove them to be more generic
    sed -i '/^At main.c:/d' "${output_log}"
    sed -i '/^- SSL error:/d' "${output_log}"
    # Apport related error that can occur in the CI. Drop from the output to be more generic
    sed -i "/^python3: can't open file '\/usr\/share\/apport\/package-hooks\/dkms_packages.py'\: \[Errno 2\] No such file or directory$/d" "${output_log}"
    sed -i "/^ERROR (dkms apport): /d" "${output_log}"
    # Swap any CC/LD/... flags (if set) with a placeholder message
    sed -i "s|\(make -j1 KERNELRELEASE=${KERNEL_VER} all\).*|\1 <omitting possibly set CC/LD/... flags>|" "${output_log}"
}

run_with_expected_output() {
    run_with_expected_error 0 "$@"
}

run_with_expected_error() {
    local expected_error_code=$1
    local dkms_command=$3
    local output_log=test_cmd_output.log
    local expected_output_log=test_cmd_expected_output.log
    local error_code=0
    local make_log

    shift
    cat > "${expected_output_log}"
    stdbuf -o L -e L "$@" > "${output_log}" 2>&1 || error_code=$?
    make_log=$(awk '{print $2}' "${output_log}" | grep make.log || true)
    if [[ "${error_code}" != "${expected_error_code}" ]] ; then
        echo "Error: command '$*' returned status ${error_code} instead of expected ${expected_error_code}"
        cat "${output_log}"
        [ -z "${make_log}" ] || cat "${make_log}"
        rm "${expected_output_log}" "${output_log}"
        return 1
    fi
    generalize_expected_output "${output_log}" "${dkms_command}"
    if ! diff -U3 "${expected_output_log}" "${output_log}" ; then
        echo >&2 "Error: unexpected output from: $*"
        rm "${expected_output_log}" "${output_log}"
        return 1
    fi
    rm "${expected_output_log}" "${output_log}"
}

# Put a command into ${tmpdir} that fails for some arguments, and otherwise
# runs the real one. Use it with PATH="${tmpdir}:${PATH}" and delete it then.
create_failing_command() {
    # $1: command
    # $2: pattern of the arguments to fail for
    # $3: what to do then, default: exit 1
    cat > "${tmpdir}/$1" << EOF
#!/bin/sh
case "\$*" in
    $2)
        echo '$1: simulated error' >&2
        ${3:-exit 1}
        ;;
esac
exec "$(command -v "$1")" "\$@"
EOF
    # A space in the pattern has to be escaped
    sh -n "${tmpdir}/$1"
    chmod +x "${tmpdir}/$1"
}

# With many locales, the decimal point is a comma
create_localized_stat() {
    cat > "${tmpdir}/stat" << EOF
#!/bin/sh
output=\$("$(command -v stat)" "\$@") || exit 1
[ "\${LC_ALL}" = C ] || output=\$(echo "\${output}" | tr . ,)
echo "\${output}"
EOF
    chmod +x "${tmpdir}/stat"
}

generalize_make_log() {
    local output_log=$1

    sed -r -i '
# timestamp on line 2
2s/.*/<timestamp>/
/# elapsed time:/s/[0-9]+:[0-9]+:[0-9]+/<hh:mm:ss>/

# minimize and unify compilation output between distributions
# we are not really interested in the compilation details
/warning: the compiler differs from the one used to build the kernel/d
/  The kernel was built by:/d
/  You are using:/d
/warning: pahole version differs from the one used to build the kernel/d
/  The kernel was built with:/d
/make(\[[0-9]+\])?: (Entering|Leaving) directory/d
s/ \[M\] /     /
/^  /s/\/var\/lib\/dkms\/.*\///
/^  AR      built-in\.a$/d
/^  Building modules, stage 2\.$/d
/^  MODPOST Module\.symvers$/d
/^  MODPOST [0-9]+ modules$/d
/^  CC      \.module-common\.o$/d
/^  BTF     dkms_(.*_)?test.ko$/d
/Skipping BTF generation for (\/var\/lib\/dkms\/.*\/)?dkms_(.*_)?test.ko due to unavailability of vmlinux$/d
/^  CLEAN   \.tmp_versions$/d
' "${output_log}"
}

check_make_log_content() {
    local make_log=$1
    local output_log=test_cmd_output.log
    local expected_output_log=test_cmd_expected_output.log

    cat > "${expected_output_log}"
    cat "$make_log" > "${output_log}"
    generalize_make_log "${output_log}"
    if ! diff -U3 "${expected_output_log}" "${output_log}" ; then
        echo >&2 "Error: unexpected make.log difference"
        rm "${expected_output_log}" "${output_log}"
        return 1
    fi
    rm "${expected_output_log}" "${output_log}"
}

check_module_source_tree_created() {
    if ! [[ -d "$1" ]] ; then
        echo >&2 "Error: directory '$1' was not created"
        exit 1
    fi
    if ! [[ -f "$1/dkms.conf" ]] ; then
        echo >&2 "Error: '$1/dkms.conf' was not found"
        exit 1
    fi
}

check_installed_module_present() {
    local path="/lib/modules/${KERNEL_VER}/${expected_dest_loc}/$1.ko${mod_compression_ext}"
    if ! [[ -e "${path}" ]] ; then
        echo >&2 "Error: module not installed in ${path}"
        exit 1
    fi
}

check_installed_module_absent() {
    local path="/lib/modules/${KERNEL_VER}/${expected_dest_loc}/$1.ko${mod_compression_ext}"
    if [[ -e "${path}" ]] ; then
        echo >&2 "Error: module not removed in ${path}"
        exit 1
    fi
}

remove_module_source_tree() {
    for p in "$@" ; do
        case "$p" in
            /usr/src/*)
                ;;
            *)
                echo "Unsupported module source tree location '$p'"
                exit 1
                ;;
        esac
    done
    echo "Removing source tree $*"
    rm -r "$@"
}

install_framework_conf()
{
    [[ $1 && $2 ]] || return
    sed "s|@tmpdir@|${tmpdir:?}|g" "$1" > "$2"
}

# sig_hashalgo itself may show bogus value if kmod version < 26
kmod_broken_hashalgo() {
    local -ri kmod_ver=$(kmod --version | sed -n 's/kmod version \([0-9]\+\).*/\1/p')

    (( kmod_ver < 26 ))
}

# Function to check if a file does not exist
file_not_exists() {
    local file="$1"
    if [ ! -e "$file" ]; then
        return 0
    else
        return 1
    fi
}

# Check if the tests are running in a chroot. Copied from dkms main script.
running_in_chroot() {
    # Check for fakechroot usage. Works without root.
    # shellcheck disable=SC2076
    [[ "${FAKECHROOT-}" == 'true' && -v FAKECHROOT_BASE && "${LD_PRELOAD-}" =~ 'libfakechroot.so' ]] && return 0

    # Check if our view of /proc/PID/mountinfo differs from the init process's view. Works without root.
    if [[ -r /proc/1/mountinfo && -r /proc/self/mountinfo ]]; then
        local init_mountinfo
        local our_mountinfo
        IFS= read -rd '' init_mountinfo < '/proc/1/mountinfo'
        IFS= read -rd '' our_mountinfo < '/proc/self/mountinfo'
        [[ "${init_mountinfo}" != "${our_mountinfo}" ]] && return 0
    fi

    # Check if our root directory differs from the init process's root directory, using inode and device numbers. Requires root.
    if [[ "$(id -u)" = 0 ]]; then
        local init_rootdir_info
        local our_rootdir_info
        init_rootdir_info="$(stat -L --format='%d %i' /proc/1/root)"
        our_rootdir_info="$(stat -L --format='%d %i' /)"
        [[ "${init_rootdir_info}" != "${our_rootdir_info}" ]] && return 0
    fi

    return 1
}

mod_compression_ext=
kernel_config="/lib/modules/${KERNEL_VER}/build/.config"
if [[ -f $kernel_config ]]; then
    if grep -q "^CONFIG_MODULE_COMPRESS_NONE=y" "${kernel_config}" ; then
        mod_compression_ext=
    elif grep -q "^CONFIG_MODULE_COMPRESS_GZIP=y" "${kernel_config}" ; then
        mod_compression_ext=.gz
    elif grep -q "^CONFIG_MODULE_COMPRESS_XZ=y" "${kernel_config}" ; then
        mod_compression_ext=.xz
    elif grep -q "^CONFIG_MODULE_COMPRESS_ZSTD=y" "${kernel_config}" ; then
        mod_compression_ext=.zst
    fi
fi

is_running_in_chroot=false
if running_in_chroot; then
    is_running_in_chroot=true
fi
try_sign_modules_file='/etc/dkms/framework.conf.d/try_sign_modules.conf'

# Compute the expected destination module location
os_id="$(sed -n 's/^ID\s*=\s*\(.*\)$/\1/p' /etc/os-release | tr -d "\"'")"
distro_sign_file_candidates=
distro_modsigkey=/var/lib/dkms/mok.key
distro_modsigcert=/var/lib/dkms/mok.pub
case "${os_id}" in
    centos | fedora | rhel | ovm | almalinux | ol | opencloudos | tencentos)
        expected_dest_loc=extra
        mod_compression_ext=.xz
        ;;
    sles | suse | opensuse*)
        expected_dest_loc=updates
        mod_compression_ext=.zst
        ;;
    arch | endeavouros)
        expected_dest_loc=updates/dkms
        ;;
    debian* | linuxmint)
        expected_dest_loc=updates/dkms
        distro_sign_file_candidates="/usr/lib/linux-kbuild-${KERNEL_VER%.*}/scripts/sign-file"
        ;;
    ubuntu)
        expected_dest_loc=updates/dkms
        distro_sign_file_candidates="/usr/bin/kmodsign /usr/src/linux-headers-${KERNEL_VER}/scripts/sign-file"
        ;;
    alpine)
        expected_dest_loc=kernel/extra
        ;;
    gentoo)
        expected_dest_loc=kernel/extra
        mod_compression_ext=
        distro_sign_file_candidates="/usr/src/linux-${KERNEL_VER}/scripts/sign-file"
        distro_modsigkey=/root/kernel_key.pem
        distro_modsigcert=/root/kernel_cert.pem
        echo "MODULES_SIGN_KEY=${distro_modsigkey}" >> /etc/portage/make.conf
        echo "MODULES_SIGN_CERT=${distro_modsigcert}" >> /etc/portage/make.conf
        ;;
    *)
        echo >&2 "Error: unknown Linux distribution ID ${os_id}"
        exit 1
        ;;
esac

echo "Checking module compression ..."
echo "config: $(grep "^CONFIG_MODULE_COMPRESS" "${kernel_config}" || true)"
echo "files: $(find "/lib/modules/${KERNEL_VER}" -name \*.ko\* 2>/dev/null | head -n1)"
echo "Expected extension: ${mod_compression_ext:-(none)}"

for sign_file in $distro_sign_file_candidates \
    "/lib/modules/${KERNEL_VER}/build/scripts/sign-file"
do
    [[ ! -x $sign_file ]] || break
done

SIGNING_PROLOGUE_command="Sign command: ${sign_file}"
SIGNING_PROLOGUE_key="Signing key: ${distro_modsigkey}"
SIGNING_PROLOGUE_cert="Public certificate (MOK): ${distro_modsigcert}"
if [[ $sign_file = "/usr/bin/kmodsign" ]]; then
    SIGNING_PROLOGUE_key="Signing key: /var/lib/shim-signed/mok/MOK.priv"
    SIGNING_PROLOGUE_cert="Public certificate (MOK): /var/lib/shim-signed/mok/MOK.der"
fi

if (( NO_SIGNING_TOOL == 0 )); then
    SIGNING_PROLOGUE="${SIGNING_PROLOGUE_command}
${SIGNING_PROLOGUE_key}
${SIGNING_PROLOGUE_cert}
"
else
    SIGNING_PROLOGUE="The kernel is built without module signing facility, modules won't be signed
"
fi

DKMS_VERSION="$(dkms --version)"


echo 'Preparing a clean test environment'
clean_dkms_env

if [[ $is_running_in_chroot = true ]] && (( NO_SIGNING_TOOL == 0 )); then
    echo 'Enabling module signing in chroot'
    install_framework_conf test/framework/try_sign_modules_true.conf "${try_sign_modules_file}"
fi

echo 'Test that there are no dkms modules installed'
run_with_expected_output dkms status -k "${KERNEL_VER}" << EOF
EOF

echo 'Test framework file hijacking'
mkdir -p /etc/dkms/framework.conf.d/
install_framework_conf test/framework/hijacking.conf /etc/dkms/framework.conf.d/dkms_test_framework.conf
run_with_expected_output dkms status -m dkms_test << EOF
EOF
rm /etc/dkms/framework.conf.d/dkms_test_framework.conf

only="${1:-}"
[[ $only ]] && echo "Running only '$only' tests"

if [[ ! $only || $only = basic ]]; then

############################################################################
echo '*** Testing dkms on a regular module'
############################################################################

echo 'Adding the test module by version (expected error)'
run_with_expected_error 2 dkms add -m dkms_test -v 1.0 << EOF

Error! Could not find module source directory.
Directory: /usr/src/dkms_test-1.0 does not exist.
EOF

echo 'Adding the test module by directory'
run_with_expected_output dkms add test/dkms_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_test-1.0
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

echo 'Adding the test module by directory again (expected error)'
run_with_expected_error 3 dkms add test/dkms_test-1.0 << EOF

Error! DKMS tree already contains: dkms_test/1.0
You cannot add the same module/version combo more than once.
EOF

echo 'Removing the test module'
run_with_expected_output dkms remove --all -m dkms_test -v 1.0 << EOF
Deleting module dkms_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF

remove_module_source_tree /usr/src/dkms_test-1.0

echo 'Adding the test module by config file'
run_with_expected_output dkms add test/dkms_test-1.0/dkms.conf << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_test-1.0
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

echo 'Adding the test module by config file again (expected error)'
run_with_expected_error 3 dkms add test/dkms_test-1.0/dkms.conf << EOF

Error! DKMS tree already contains: dkms_test/1.0
You cannot add the same module/version combo more than once.
EOF

echo 'Removing the test module'
run_with_expected_output dkms remove --all -m dkms_test -v 1.0 << EOF
Deleting module dkms_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF

echo 'Adding the test module by version'
run_with_expected_output dkms add -m dkms_test -v 1.0 << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

echo 'Adding the test module by version again (expected error)'
run_with_expected_error 3 dkms add -m dkms_test -v 1.0 << EOF

Error! DKMS tree already contains: dkms_test/1.0
You cannot add the same module/version combo more than once.
EOF

echo 'Building the test module'
set_signing_message "dkms_test" "1.0"
run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF

echo 'Checking make.log content'
check_make_log_content "/var/lib/dkms/dkms_test/1.0/${KERNEL_VER}/${KERNEL_ARCH}/log/make.log" << EOF
DKMS (${DKMS_VERSION}) make.log for dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
<timestamp>

Building module(s)
# command: make -j1 KERNELRELEASE=${KERNEL_VER} -C /lib/modules/${KERNEL_VER}/build M=/var/lib/dkms/dkms_test/1.0/build
  CC      dkms_test.o
  CC      dkms_test.mod.o
  LD      dkms_test.ko

# exit code: 0
# elapsed time: <hh:mm:ss>
----------------------------------------------------------------
EOF

echo 'Building the test module again'
run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 already built for kernel ${KERNEL_VER} (${KERNEL_ARCH}), skip. You may override by specifying --force.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF

echo 'Building the test module for a kernel without headers installed (expected error)'
run_with_expected_error 21 dkms build -k "${KERNEL_VER}-noheaders" -m dkms_test -v 1.0 << EOF

Error! Your kernel headers for kernel ${KERNEL_VER}-noheaders cannot be found at /lib/modules/${KERNEL_VER}-noheaders/build or /lib/modules/${KERNEL_VER}-noheaders/source.
Please install your distribution's kernel headers package matching ${KERNEL_VER}-noheaders, or use the --kernelsourcedir option to tell DKMS where it's located.
EOF

echo 'Building the test module for more than one kernel version (same version twice for this test)'
run_with_expected_output dkms build -k "${KERNEL_VER}" -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 already built for kernel ${KERNEL_VER} (${KERNEL_ARCH}), skip. You may override by specifying --force.
Module dkms_test/1.0 already built for kernel ${KERNEL_VER} (${KERNEL_ARCH}), skip. You may override by specifying --force.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF

echo 'Building the test module again by force'
run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_test -v 1.0 --force << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF

echo 'Installing the test module'
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
if ! [[ -f "/lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}" ]] ; then
    echo >&2 "Error: module not found in /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}"
    exit 1
fi

echo 'Installing the test module again'
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 already installed on kernel ${KERNEL_VER} (${KERNEL_ARCH}), skip. You may override by specifying --force.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Installing the test module again by force'
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_test -v 1.0 --force << EOF
Module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Checking modinfo'
run_with_expected_output sh -c "$(declare -f modinfo_quad); modinfo_quad /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}" << EOF
description:    A Simple dkms test module
filename:       /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
license:        GPL
version:        1.0
EOF

echo 'Enable post-transaction command and install the module'
mkdir -p /etc/dkms/framework.conf.d/
install_framework_conf test/framework/post_transaction.conf /etc/dkms/framework.conf.d/dkms_test_framework.conf
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_test -v 1.0 --force << EOF
Module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
Executing post-transaction command... done.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Checking post_transacion.log content'
check_make_log_content "/var/lib/dkms/post_transaction.log" << EOF

<timestamp>
# command: echo This is a test message as post transaction. Kernel version is ${KERNEL_VER}
This is a test message as post transaction. Kernel version is ${KERNEL_VER}

# exit code: 0
# elapsed time: <hh:mm:ss>
----------------------------------------------------------------
EOF

echo 'Defer the post-transaction command in an RPM scriptlet'
for _ in 1 2; do
    run_with_expected_output env DKMS_RPM_SCRIPTLET=1 dkms install -k "${KERNEL_VER}" -m dkms_test -v 1.0 --force << EOF
Module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
EOF
done

echo 'Execute the deferred post-transaction command only once'
run_with_expected_output dkms post_transaction << EOF
Executing post-transaction command... done.
EOF
check_make_log_content "/var/lib/dkms/post_transaction.log" << EOF

<timestamp>
# command: echo This is a test message as post transaction. Kernel version is ${KERNEL_VER}
This is a test message as post transaction. Kernel version is ${KERNEL_VER}

# exit code: 0
# elapsed time: <hh:mm:ss>
----------------------------------------------------------------
EOF
run_with_expected_output dkms post_transaction << EOF
EOF

rm /etc/dkms/framework.conf.d/dkms_test_framework.conf

echo 'Uninstalling the test module'
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF
if [[ -e "/lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}" ]] ; then
    echo >&2 "Error: module not removed in /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}"
    exit 1
fi

echo 'Uninstalling the test module again'
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF

echo 'Unbuilding the test module'
run_with_expected_output dkms unbuild -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

echo 'Unbuilding the test module again'
run_with_expected_output dkms unbuild -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
Module dkms_test/1.0 is not built for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

echo 'Removing the test module'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
Module dkms_test/1.0 is not built for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF
if ! [[ -d /usr/src/dkms_test-1.0 ]] ; then
    echo >&2 'Error: directory /usr/src/dkms_test-1.0 was removed'
    exit 1
fi

echo 'Installing the test module by version (combining add, build, install)'
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0

${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
if ! [[ -f "/lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}" ]] ; then
    echo >&2 "Error: module not found in /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}"
    exit 1
fi

echo 'Checking modinfo'
run_with_expected_output sh -c "$(declare -f modinfo_quad); modinfo_quad /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}" << EOF
description:    A Simple dkms test module
filename:       /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
license:        GPL
version:        1.0
EOF

echo 'Removing the test module with --all'
run_with_expected_output dkms remove --all -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Deleting module dkms_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF
if [[ -e "/lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}" ]] ; then
    echo >&2 "Error: module not removed in /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}"
    exit 1
fi

remove_module_source_tree /usr/src/dkms_test-1.0

echo 'Checking that the environment is clean again'
check_no_dkms_test

fi  # basic tests

if [[ ! $only || $only = signing ]]; then

if (( NO_SIGNING_TOOL == 0 )); then
    ############################################################################
    echo '*** Testing module signing'
    ############################################################################

    echo 'Adding the test module'
    run_with_expected_output dkms add test/dkms_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0
EOF
    check_module_source_tree_created /usr/src/dkms_test-1.0
    run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

    echo 'Building the test module with bad sign_file path in framework file'
    install_framework_conf test/framework/bad_sign_file_path.conf /etc/dkms/framework.conf.d/dkms_test_framework.conf
    run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_test -v 1.0 --force << EOF
Sign command: /no/such/file
Binary /no/such/file not found, modules won't be signed

Building module(s)... done.
EOF

    echo 'Building the test module with bad mok_signing_key path in framework file'
    install_framework_conf test/framework/bad_key_file_path.conf /etc/dkms/framework.conf.d/dkms_test_framework.conf
    run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_test -v 1.0 --force << EOF
${SIGNING_PROLOGUE_command}
Signing key: /no/such/path.key
Public certificate (MOK): /var/lib/dkms/mok.pub
Key file /no/such/path.key not found and can't be generated, modules won't be signed

Building module(s)... done.
EOF

    echo 'Building the test module with bad mok_certificate path in framework file'
    install_framework_conf test/framework/bad_cert_file_path.conf /etc/dkms/framework.conf.d/dkms_test_framework.conf
    run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_test -v 1.0 --force << EOF
${SIGNING_PROLOGUE_command}
Signing key: ${tmpdir}/dkms_test_private_key
Public certificate (MOK): /no/such/path.crt
Certificate file /no/such/path.crt not found and can't be generated, modules won't be signed

Building module(s)... done.
EOF

    echo 'Building the test module with a failing sign_file command'
    install_framework_conf test/framework/fail_sign_file_path.conf /etc/dkms/framework.conf.d/dkms_test_framework.conf
    set_signing_message "dkms_test" "1.0"
    run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_test -v 1.0 --force << EOF
Sign command: /bin/false
Signing key: ${tmpdir}/dkms_test_private_key
Public certificate (MOK): ${tmpdir}/dkms_test_certificate

Building module(s)... done.${SIGNING_MESSAGE}
Warning: Failed to sign module '/var/lib/dkms/dkms_test/1.0/build/dkms_test.ko'!

EOF

    echo 'Building the test module with a missing mok_signing_pin_file'
    install_framework_conf test/framework/pin_file.conf /etc/dkms/framework.conf.d/dkms_test_framework.conf
    cat > "${tmpdir}/dkms_test_sign_file" << EOF
#!/bin/sh
printf '%s\n' "\$KBUILD_SIGN_PIN" > "${tmpdir}/dkms_test_pin_used"
EOF
    chmod +x "${tmpdir}/dkms_test_sign_file"
    run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_test -v 1.0 --force << EOF
Sign command: ${tmpdir}/dkms_test_sign_file
PIN file ${tmpdir}/dkms_test_pin not found, modules won't be signed

Building module(s)... done.
EOF

    echo 'Building the test module with mok_signing_pin_file'
    # shellcheck disable=SC2016
    echo 'a$$b  "c\d`e' > "${tmpdir}/dkms_test_pin"
    run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_test -v 1.0 --force << EOF
Sign command: ${tmpdir}/dkms_test_sign_file
Signing key: ${tmpdir}/dkms_test_private_key
Public certificate (MOK): ${tmpdir}/dkms_test_certificate

Building module(s)... done.${SIGNING_MESSAGE}
EOF
    if ! cmp "${tmpdir}/dkms_test_pin" "${tmpdir}/dkms_test_pin_used"; then
        echo >&2 "Error: sign_file did not get the content of mok_signing_pin_file"
        exit 1
    fi
    rm "${tmpdir}/dkms_test_sign_file" "${tmpdir}/dkms_test_pin" "${tmpdir}/dkms_test_pin_used"
    rm "${tmpdir}/dkms_test_private_key"

    echo 'Building the test module with Secure Boot and a certificate that is not enrolled'
    # $1: output of mokutil --sb-state, $2: output of mokutil --test-key, $3: number of times the hint is expected
    # $4: name of the certificate as printed in the hint
    check_mok_hint() {
        cat > "${tmpdir}/mokutil" << EOF
#!/bin/sh
if [ "\$1" = --sb-state ]; then
    printf '%b\n' '$1'
else
    echo "\$2 $2"
fi
EOF
        chmod +x "${tmpdir}/mokutil"
        PATH="${tmpdir}:${PATH}" dkms build -k "${KERNEL_VER}" -m dkms_test -v 1.0 --force > "${tmpdir}/mok_hint.log" 2>&1
        if [[ $(grep -cxF "mokutil --import ${tmpdir}/${4:-dkms_test_certificate}" "${tmpdir}/mok_hint.log") != "$3" ]]; then
            echo >&2 "Error: expected the hint to enroll the certificate $3 times with '$1' and '$2'"
            cat "${tmpdir}/mok_hint.log" >&2
            return 1
        fi
    }
    install_framework_conf test/framework/temp_key_cert.conf /etc/dkms/framework.conf.d/dkms_test_framework.conf
    check_mok_hint 'SecureBoot enabled' 'is not enrolled' 1
    check_mok_hint 'SecureBoot enabled' 'is already enrolled' 0
    check_mok_hint 'SecureBoot enabled\nSecureBoot validation is disabled in shim' 'is not enrolled' 0
    check_mok_hint 'SecureBoot disabled' 'is not enrolled' 0

    echo 'Building the test module with a space in the path of the certificate'
    mv "${tmpdir}/dkms_test_certificate" "${tmpdir}/dkms_test certificate"
    sed -i 's/dkms_test_certificate/dkms_test certificate/' /etc/dkms/framework.conf.d/dkms_test_framework.conf
    check_mok_hint 'SecureBoot enabled' 'is not enrolled' 1 'dkms_test\ certificate'
    rm "${tmpdir}/mokutil" "${tmpdir}/mok_hint.log" "${tmpdir}/dkms_test_private_key" "${tmpdir}/dkms_test certificate"

    echo 'Building the test module with path contains variables in framework file'
    mkdir "${tmpdir}/dkms_test_dir_${KERNEL_VER}/"
    install_framework_conf test/framework/variables_in_path.conf /etc/dkms/framework.conf.d/dkms_test_framework.conf
    run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_test -v 1.0 --force << EOF
Sign command: /lib/modules/${KERNEL_VER}/build/scripts/sign-file
Signing key: ${tmpdir}/dkms_test_dir_${KERNEL_VER}/key
Public certificate (MOK): ${tmpdir}/dkms_test_dir_${KERNEL_VER}/cert

Building module(s)... done.${SIGNING_MESSAGE}
EOF
    rm -r "${tmpdir}/dkms_test_dir_${KERNEL_VER}/"

    BUILT_MODULE_PATH="/var/lib/dkms/dkms_test/1.0/${KERNEL_VER}/${KERNEL_ARCH}/module/dkms_test.ko${mod_compression_ext}"
    CURRENT_HASH="$(modinfo -F sig_hashalgo "${BUILT_MODULE_PATH}")"

    install_framework_conf test/framework/temp_key_cert.conf /etc/dkms/framework.conf.d/dkms_test_framework.conf
    SIGNING_PROLOGUE_tmp_key_cert="${SIGNING_PROLOGUE_command}
Signing key: ${tmpdir}/dkms_test_private_key
Public certificate (MOK): ${tmpdir}/dkms_test_certificate
"

    echo 'Building the test module using a different hash algorithm'
    if kmod_broken_hashalgo; then
        echo '  Current kmod has broken hash algorithm code. Skipping...'
    elif [[ "${CURRENT_HASH}" == "unknown" ]]; then
        echo '  Current kmod reports unknown hash algorithm. Skipping...'
    else
        if [[ "${CURRENT_HASH}" == "sha512" ]]; then
            ALTER_HASH="sha256"
        else
            ALTER_HASH="sha512"
        fi
        echo "CONFIG_MODULE_SIG_HASH=\"${ALTER_HASH}\"" > "${tmpdir}/dkms_test_kconfig"
        run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_test -v 1.0 --config "${tmpdir}/dkms_test_kconfig" --force << EOF
${SIGNING_PROLOGUE_tmp_key_cert}
Building module(s)... done.${SIGNING_MESSAGE}
EOF
        run_with_expected_output sh -c "modinfo -F sig_hashalgo '${BUILT_MODULE_PATH}'" << EOF
${ALTER_HASH}
EOF
        rm "${tmpdir}/dkms_test_kconfig"
    fi

    echo 'Building the test module again by force'
    run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_test -v 1.0 --force << EOF
${SIGNING_PROLOGUE_tmp_key_cert}
Building module(s)... done.${SIGNING_MESSAGE}
EOF
    run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF

    echo ' Extracting serial number (aka sig_key in modinfo) from the certificate'
    CERT_SERIAL="$(cert_serial "${tmpdir}/dkms_test_certificate")"

    echo 'Installing the test module'
    run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
EOF
    run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Checking modinfo'
run_with_expected_output sh -c "$(declare -f modinfo_quad); modinfo_quad /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}" << EOF
description:    A Simple dkms test module
filename:       /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
license:        GPL
version:        1.0
EOF

    echo ' Checking module signature'
    SIG_KEY="$(modinfo -F sig_key "/lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}" | tr -d ':')"
    SIG_HASH="$(modinfo -F sig_hashalgo "/lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}")"

    if kmod_broken_hashalgo; then
        echo '  Current kmod has broken hash algorithm code. Skipping...'
    elif [[ "${SIG_HASH}" == "unknown" ]]; then
        echo '  Current kmod reports unknown hash algorithm. Skipping...'
    elif [[ ! "${SIG_KEY}" ]]; then
        # kmod may not be linked with openssl and thus can't extract the key from module
        echo >&2 "Error: module was not signed, or key is unknown"
        exit 1
    else
        run_with_expected_output sh -c "echo '${SIG_KEY}'" << EOF
${CERT_SERIAL}
EOF
    fi

    echo 'Removing the test module'
    run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Deleting module dkms_test/1.0 completely from the DKMS tree.
EOF
    run_status_with_expected_output 'dkms_test' << EOF
EOF

    remove_module_source_tree /usr/src/dkms_test-1.0

    echo 'Installing the test module (combining add, build, install)'
    run_with_expected_output dkms install -k "${KERNEL_VER}" test/dkms_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0

${SIGNING_PROLOGUE_tmp_key_cert}
Building module(s)... done.${SIGNING_MESSAGE}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
EOF
    check_module_source_tree_created /usr/src/dkms_test-1.0
    run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

    echo 'Checking modinfo'
    run_with_expected_output sh -c "$(declare -f modinfo_quad); modinfo_quad /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}" << EOF
description:    A Simple dkms test module
filename:       /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
license:        GPL
version:        1.0
EOF

    echo ' Checking module signature'
    SIG_KEY="$(modinfo -F sig_key "/lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}" | tr -d ':')"
    SIG_HASH="$(modinfo -F sig_hashalgo "/lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}")"

    if kmod_broken_hashalgo; then
        echo '  Current kmod has broken hash algorithm code. Skipping...'
    elif [[ "${SIG_HASH}" == "unknown" ]]; then
        echo '  Current kmod reports unknown hash algorithm. Skipping...'
    elif [[ ! "${SIG_KEY}" ]]; then
        # kmod may not be linked with openssl and thus can't extract the key from module
        echo >&2 "Error: module was not signed, or key is unknown"
        exit 1
    else
        run_with_expected_output sh -c "echo '${SIG_KEY}'" << EOF
${CERT_SERIAL}
EOF
    fi

    echo 'Removing the test module'
    run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Deleting module dkms_test/1.0 completely from the DKMS tree.
EOF
    run_status_with_expected_output 'dkms_test' << EOF
EOF

    echo 'Adding the test module'
    run_with_expected_output dkms add test/dkms_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0
EOF
    check_module_source_tree_created /usr/src/dkms_test-1.0
    run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

    echo 'Building the test module with try_sign_modules=false'
    install_framework_conf test/framework/try_sign_modules_false.conf "${try_sign_modules_file}"
    run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_test -v 1.0 --force << EOF
Module signing is disabled by policy, modules won't be signed

Building module(s)... done.
EOF

    echo 'Building the test module with try_sign_modules=true'
    install_framework_conf test/framework/try_sign_modules_true.conf "${try_sign_modules_file}"
    run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_test -v 1.0 --force << EOF
${SIGNING_PROLOGUE_tmp_key_cert}
Building module(s)... done.${SIGNING_MESSAGE}
EOF

    if [[ $is_running_in_chroot = true ]]; then
        echo 'Building the test module in a chroot with try_sign_modules=not_in_chroot'
        install_framework_conf test/framework/try_sign_modules_not_in_chroot.conf "${try_sign_modules_file}"
        run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_test -v 1.0 --force << EOF
Running in chroot, modules won't be signed

Building module(s)... done.
EOF

        echo 'Re-enabling module signing in chroot'
        install_framework_conf test/framework/try_sign_modules_true.conf "${try_sign_modules_file}"
    else
        echo 'Removing try_sign_modules configuration'
        rm "${try_sign_modules_file}"
    fi

    echo 'Removing the test module'
    run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_test/1.0 completely from the DKMS tree.
EOF
    run_status_with_expected_output 'dkms_test' << EOF
EOF

    echo 'Removing temporary files'
    rm "${tmpdir}/dkms_test_private_key" "${tmpdir}/dkms_test_certificate"
    rm /etc/dkms/framework.conf.d/dkms_test_framework.conf

    remove_module_source_tree /usr/src/dkms_test-1.0

    echo 'Checking that the environment is clean again'
    check_no_dkms_test
fi

fi  # signing tests

if [[ ! $only || $only = autoinstall ]]; then

############################################################################
echo '*** Testing dkms autoinstall/kernel_{postinst/prerm}, dkms_autoinstaller'
############################################################################

set_signing_message "dkms_test" "1.0"

echo 'Testing without modules and without headers'

echo ' Running dkms autoinstall'
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}-noheaders" << EOF
EOF

if [[ -x /usr/lib/dkms/dkms_autoinstaller ]]; then
echo ' Running dkms_autoinstaller'
run_with_expected_output /usr/lib/dkms/dkms_autoinstaller start "${KERNEL_VER}-noheaders" << EOF
Automatic installation of modules for kernel ${KERNEL_VER}-noheaders was skipped since the kernel headers for this kernel do not seem to be installed.
EOF
fi

echo ' Running dkms kernel_postinst'
run_with_expected_output dkms kernel_postinst -k "${KERNEL_VER}-noheaders" << EOF
EOF

echo ' Running dkms kernel_prerm'
run_with_expected_output dkms kernel_prerm -k "${KERNEL_VER}-noheaders" << EOF
EOF

echo 'Testing without modules but with /etc/dkms/no-autoinstall'
touch /etc/dkms/no-autoinstall

echo ' Running dkms autoinstall'
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
Automatic installation of modules has been disabled.
EOF

if [[ -x /usr/lib/dkms/dkms_autoinstaller ]]; then
echo ' Running dkms_autoinstaller'
run_with_expected_output /usr/lib/dkms/dkms_autoinstaller start "${KERNEL_VER}" << EOF
Automatic installation of modules has been disabled.
EOF
fi

echo ' Running dkms kernel_postinst'
run_with_expected_output dkms kernel_postinst -k "${KERNEL_VER}" << EOF
Automatic installation of modules has been disabled.
EOF

echo ' Running dkms kernel_prerm'
run_with_expected_output dkms kernel_prerm -k "${KERNEL_VER}" << EOF
EOF

rm -f /etc/dkms/no-autoinstall

echo 'Testing without modules'

echo ' Running dkms autoinstall'
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
EOF

if [[ -x /usr/lib/dkms/dkms_autoinstaller ]]; then
echo ' Running dkms_autoinstaller'
run_with_expected_output /usr/lib/dkms/dkms_autoinstaller start "${KERNEL_VER}" << EOF
EOF
fi

echo ' Running dkms kernel_postinst'
run_with_expected_output dkms kernel_postinst -k "${KERNEL_VER}" << EOF
EOF

echo ' Running dkms kernel_prerm'
run_with_expected_output dkms kernel_prerm -k "${KERNEL_VER}" << EOF
EOF

echo 'Building the test module by config file (combining add, build)'
run_with_expected_output dkms build -k "${KERNEL_VER}" test/dkms_test-1.0/dkms.conf << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0

${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
EOF
check_module_source_tree_created /usr/src/dkms_test-1.0
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF

echo 'Running dkms autoinstall (module built but not installed)'
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
Autoinstall of module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Autoinstall on ${KERNEL_VER} succeeded for module(s) dkms_test.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Unbuilding the test module'
run_with_expected_output dkms unbuild -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

echo 'Testing without headers'

echo ' Running dkms autoinstall (expected error)'
run_with_expected_error 21 dkms autoinstall -k "${KERNEL_VER}-noheaders" << EOF

Error! Your kernel headers for kernel ${KERNEL_VER}-noheaders cannot be found at /lib/modules/${KERNEL_VER}-noheaders/build or /lib/modules/${KERNEL_VER}-noheaders/source.
Please install your distribution's kernel headers package matching ${KERNEL_VER}-noheaders, or use the --kernelsourcedir option to tell DKMS where it's located.
EOF

if [[ -x /usr/lib/dkms/dkms_autoinstaller ]]; then
echo ' Running dkms_autoinstaller'
run_with_expected_output /usr/lib/dkms/dkms_autoinstaller start "${KERNEL_VER}-noheaders" << EOF
Automatic installation of modules for kernel ${KERNEL_VER}-noheaders was skipped since the kernel headers for this kernel do not seem to be installed.
EOF
fi

echo ' Running dkms kernel_postinst (expected error)'
run_with_expected_error 21 dkms kernel_postinst -k "${KERNEL_VER}-noheaders" << EOF

Error! Your kernel headers for kernel ${KERNEL_VER}-noheaders cannot be found at /lib/modules/${KERNEL_VER}-noheaders/build or /lib/modules/${KERNEL_VER}-noheaders/source.
Please install your distribution's kernel headers package matching ${KERNEL_VER}-noheaders, or use the --kernelsourcedir option to tell DKMS where it's located.
EOF

echo ' Running dkms kernel_prerm'
run_with_expected_output dkms kernel_prerm -k "${KERNEL_VER}-noheaders" << EOF
EOF

echo 'Testing with /etc/dkms/no-autoinstall'
touch /etc/dkms/no-autoinstall

echo ' Running dkms autoinstall'
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
Automatic installation of modules has been disabled.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

if [[ -x /usr/lib/dkms/dkms_autoinstaller ]]; then
echo ' Running dkms_autoinstaller'
run_with_expected_output /usr/lib/dkms/dkms_autoinstaller start "${KERNEL_VER}" << EOF
Automatic installation of modules has been disabled.
EOF
fi

echo ' Running dkms kernel_postinst'
run_with_expected_output dkms kernel_postinst -k "${KERNEL_VER}" << EOF
Automatic installation of modules has been disabled.
EOF

echo ' Installing the test module'
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
EOF

echo ' Running dkms kernel_prerm'
run_with_expected_output dkms kernel_prerm -k "${KERNEL_VER}" << EOF
dkms: removing module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}

Running depmod... done.
EOF

rm -f /etc/dkms/no-autoinstall

echo 'Running dkms autoinstall --all (expected error)'
run_with_expected_error 5 dkms autoinstall --all << EOF

Error! The action autoinstall does not support the --all parameter.
EOF

echo 'Running dkms autoinstall for more than one kernel version (same version twice for this test) (expected error)'
run_with_expected_error 4 dkms autoinstall -k "${KERNEL_VER}" -k "${KERNEL_VER}" << EOF

Error! The action autoinstall does not support multiple kernel version parameters on the command line.
EOF

echo 'Running dkms autoinstall'
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
${SIGNING_PROLOGUE}
Autoinstall of module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Building module(s)... done.${SIGNING_MESSAGE}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Autoinstall on ${KERNEL_VER} succeeded for module(s) dkms_test.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Running dkms autoinstall again'
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

if [[ -x /usr/lib/dkms/dkms_autoinstaller ]]; then
echo 'Unbuilding the test module'
run_with_expected_output dkms unbuild -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

echo 'Running dkms_autoinstaller'
run_with_expected_output /usr/lib/dkms/dkms_autoinstaller start "${KERNEL_VER}" << EOF
${SIGNING_PROLOGUE}
Autoinstall of module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Building module(s)... done.${SIGNING_MESSAGE}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Autoinstall on ${KERNEL_VER} succeeded for module(s) dkms_test.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Running dkms_autoinstaller again'
run_with_expected_output /usr/lib/dkms/dkms_autoinstaller start "${KERNEL_VER}" << EOF
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
fi

echo 'Unbuilding the test module'
run_with_expected_output dkms unbuild -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

echo 'Running dkms autoinstall with a post-transaction command'
mkdir -p /etc/dkms/framework.conf.d/
install_framework_conf test/framework/post_transaction.conf /etc/dkms/framework.conf.d/dkms_test_framework.conf
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
${SIGNING_PROLOGUE}
Autoinstall of module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Building module(s)... done.${SIGNING_MESSAGE}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Autoinstall on ${KERNEL_VER} succeeded for module(s) dkms_test.
Executing post-transaction command... done.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Running dkms autoinstall with a post-transaction command again (nothing to install)'
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
EOF
rm /etc/dkms/framework.conf.d/dkms_test_framework.conf

echo 'Running dkms kernel_prerm w/o kernel argument (expected error)'
run_with_expected_error 4 dkms kernel_prerm << EOF

Error! The action kernel_prerm requires exactly one kernel version parameter on the command line.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Running dkms kernel_prerm'
run_with_expected_output dkms kernel_prerm -k "${KERNEL_VER}" << EOF
dkms: removing module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}

Running depmod... done.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

echo 'Running dkms kernel_prerm again'
run_with_expected_output dkms kernel_prerm -k "${KERNEL_VER}" << EOF
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

echo 'Building the test module'
run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF

echo 'Running dkms kernel_prerm (module built but not installed)'
run_with_expected_output dkms kernel_prerm -k "${KERNEL_VER}" << EOF
dkms: removing module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Module dkms_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

echo 'Running dkms kernel_prerm (the uninstallation was interrupted before depmod)'
dkms build -k "${KERNEL_VER}" -m dkms_test -v 1.0 > /dev/null
touch "/var/lib/dkms/depmod-pending-${KERNEL_VER}-${KERNEL_ARCH}"
run_with_expected_output dkms kernel_prerm -k "${KERNEL_VER}" << EOF
dkms: removing module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Module dkms_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Running depmod... done.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

echo 'Running dkms kernel_preinst and kernel_prerm while depmod fails'
# It is not run without modules.dep
depmod "${KERNEL_VER}"
for command in kernel_preinst kernel_prerm; do
    dkms install -k "${KERNEL_VER}" -m dkms_test -v 1.0 > /dev/null
    create_failing_command depmod '*'
    # The kernel can still be removed then
    PATH="${tmpdir}:${PATH}" dkms "${command}" -k "${KERNEL_VER}" > /dev/null 2>&1
    rm "${tmpdir}/depmod"
    if ! grep -q dkms_test "/lib/modules/${KERNEL_VER}/modules.dep"; then
        echo >&2 'Error: depmod did run'
        exit 1
    fi
    run_with_expected_output dkms "${command}" -k "${KERNEL_VER}" << EOF
Running depmod... done.
EOF
    if grep dkms_test "/lib/modules/${KERNEL_VER}/modules.dep"; then
        echo >&2 'Error: depmod did not run'
        exit 1
    fi
done
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

echo 'Running dkms kernel_postinst w/o kernel argument (expected error)'
run_with_expected_error 4 dkms kernel_postinst << EOF

Error! The action kernel_postinst requires exactly one kernel version parameter on the command line.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

echo 'Running dkms kernel_postinst'
run_with_expected_output dkms kernel_postinst -k "${KERNEL_VER}" << EOF
${SIGNING_PROLOGUE}
Autoinstall of module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Building module(s)... done.${SIGNING_MESSAGE}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Autoinstall on ${KERNEL_VER} succeeded for module(s) dkms_test.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Running dkms kernel_postinst again'
run_with_expected_output dkms kernel_postinst -k "${KERNEL_VER}" << EOF
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Removing the test module'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Deleting module dkms_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF

remove_module_source_tree /usr/src/dkms_test-1.0

echo 'Adding failing test module'
run_with_expected_output dkms add test/dkms_failing_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_failing_test/1.0/source -> /usr/src/dkms_failing_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_failing_test-1.0

echo ' Running autoinstall with failing test module (expected error)'
run_with_expected_error 11 dkms autoinstall -k "${KERNEL_VER}" << EOF
${SIGNING_PROLOGUE}
Autoinstall of module dkms_failing_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Building module(s)...(bad exit status: 2)
Failed command:
make -j1 KERNELRELEASE=${KERNEL_VER} all <omitting possibly set CC/LD/... flags>

Error! Bad return status for module build on kernel: ${KERNEL_VER} (${KERNEL_ARCH})
Consult /var/lib/dkms/dkms_failing_test/1.0/build/make.log for more information.

Autoinstall on ${KERNEL_VER} failed for module(s) dkms_failing_test(10).

Error! One or more modules failed to install during autoinstall.
Refer to previous errors for more information.
EOF

if [[ -x /usr/lib/dkms/dkms_autoinstaller ]]; then
echo ' Running dkms_autoinstaller with failing test module (expected error)'
run_with_expected_error 1 /usr/lib/dkms/dkms_autoinstaller start "${KERNEL_VER}" << EOF
${SIGNING_PROLOGUE}
Autoinstall of module dkms_failing_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Building module(s)...(bad exit status: 2)
Failed command:
make -j1 KERNELRELEASE=${KERNEL_VER} all <omitting possibly set CC/LD/... flags>

Error! Bad return status for module build on kernel: ${KERNEL_VER} (${KERNEL_ARCH})
Consult /var/lib/dkms/dkms_failing_test/1.0/build/make.log for more information.

Autoinstall on ${KERNEL_VER} failed for module(s) dkms_failing_test(10).

Error! One or more modules failed to install during autoinstall.
Refer to previous errors for more information.
EOF
fi

echo ' Running dkms kernel_postinst with failing test module (expected error)'
run_with_expected_error 11 dkms kernel_postinst -k "${KERNEL_VER}" << EOF
${SIGNING_PROLOGUE}
Autoinstall of module dkms_failing_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Building module(s)...(bad exit status: 2)
Failed command:
make -j1 KERNELRELEASE=${KERNEL_VER} all <omitting possibly set CC/LD/... flags>

Error! Bad return status for module build on kernel: ${KERNEL_VER} (${KERNEL_ARCH})
Consult /var/lib/dkms/dkms_failing_test/1.0/build/make.log for more information.

Autoinstall on ${KERNEL_VER} failed for module(s) dkms_failing_test(10).

Error! One or more modules failed to install during autoinstall.
Refer to previous errors for more information.
EOF

echo ' Removing failing test module'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_failing_test -v 1.0 << EOF
Module dkms_failing_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
Module dkms_failing_test/1.0 is not built for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_failing_test/1.0 completely from the DKMS tree.
EOF

remove_module_source_tree /usr/src/dkms_failing_test-1.0

echo 'Checking that the environment is clean again'
check_no_dkms_test

fi  # autoinstall tests

if [[ ! $only || $only = noautoinstall ]]; then

############################################################################
echo '*** Testing dkms on a module with AUTOINSTALL=""'
############################################################################

echo 'Adding the noautoinstall test module'
run_with_expected_output dkms add test/dkms_noautoinstall_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_noautoinstall_test/1.0/source -> /usr/src/dkms_noautoinstall_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_noautoinstall_test-1.0
run_status_with_expected_output 'dkms_noautoinstall_test' << EOF
dkms_noautoinstall_test/1.0: added
EOF

echo 'Running dkms autoinstall'
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
EOF
run_status_with_expected_output 'dkms_noautoinstall_test' << EOF
dkms_noautoinstall_test/1.0: added
EOF

if [[ -x /usr/lib/dkms/dkms_autoinstaller ]]; then
echo 'Running dkms_autoinstaller'
run_with_expected_output /usr/lib/dkms/dkms_autoinstaller start "${KERNEL_VER}" << EOF
EOF
run_status_with_expected_output 'dkms_noautoinstall_test' << EOF
dkms_noautoinstall_test/1.0: added
EOF
fi

echo 'Running dkms kernel_postinst'
run_with_expected_output dkms kernel_postinst -k "${KERNEL_VER}" << EOF
EOF
run_status_with_expected_output 'dkms_noautoinstall_test' << EOF
dkms_noautoinstall_test/1.0: added
EOF

echo 'Building the noautoinstall test module'
set_signing_message "dkms_noautoinstall_test" "1.0"
run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_noautoinstall_test -v 1.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
EOF
run_status_with_expected_output 'dkms_noautoinstall_test' << EOF
dkms_noautoinstall_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF

echo 'Installing the noautoinstall test module'
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_noautoinstall_test -v 1.0 << EOF
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_noautoinstall_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_noautoinstall_test' << EOF
dkms_noautoinstall_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Running dkms kernel_prerm'
run_with_expected_output dkms kernel_prerm -k "${KERNEL_VER}" << EOF
dkms: removing module dkms_noautoinstall_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Module dkms_noautoinstall_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_noautoinstall_test.ko${mod_compression_ext}

Running depmod... done.
EOF
run_status_with_expected_output 'dkms_noautoinstall_test' << EOF
dkms_noautoinstall_test/1.0: added
EOF

echo 'Installing the noautoinstall test module'
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_noautoinstall_test -v 1.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_noautoinstall_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_noautoinstall_test' << EOF
dkms_noautoinstall_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Uninstalling the noautoinstall test module'
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_noautoinstall_test -v 1.0 << EOF
Module dkms_noautoinstall_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_noautoinstall_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_noautoinstall_test' << EOF
dkms_noautoinstall_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF

echo 'Unbuilding the noautoinstall test module'
run_with_expected_output dkms unbuild -k "${KERNEL_VER}" -m dkms_noautoinstall_test -v 1.0 << EOF
Module dkms_noautoinstall_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
EOF
run_status_with_expected_output 'dkms_noautoinstall_test' << EOF
dkms_noautoinstall_test/1.0: added
EOF

echo 'Removing the noautoinstall test module'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_noautoinstall_test -v 1.0 << EOF
Module dkms_noautoinstall_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
Module dkms_noautoinstall_test/1.0 is not built for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_noautoinstall_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_noautoinstall_test' << EOF
EOF

remove_module_source_tree /usr/src/dkms_noautoinstall_test-1.0

echo 'Checking that the environment is clean again'
check_no_dkms_test

fi  # noautoinstall tests

if [[ ! $only || $only = dependencies ]]; then

############################################################################
echo '*** Testing dkms modules with dependencies'
############################################################################

set_signing_message "dkms_dependencies_test" "1.0"
SIGNING_MESSAGE_dependencies="$SIGNING_MESSAGE"
set_signing_message "dkms_test" "1.0"

echo 'Adding the prerequisite test module'
run_with_expected_output dkms add test/dkms_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_test-1.0
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF
run_status_with_expected_output 'dkms_dependencies_test' << EOF
EOF

echo 'Running dkms autoinstall'
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
${SIGNING_PROLOGUE}
Autoinstall of module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Building module(s)... done.${SIGNING_MESSAGE}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Autoinstall on ${KERNEL_VER} succeeded for module(s) dkms_test.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
run_status_with_expected_output 'dkms_dependencies_test' << EOF
EOF

echo 'Adding test module with dependencies'
run_with_expected_output dkms add test/dkms_dependencies_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_dependencies_test/1.0/source -> /usr/src/dkms_dependencies_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_dependencies_test-1.0
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
run_status_with_expected_output 'dkms_dependencies_test' << EOF
dkms_dependencies_test/1.0: added
EOF

echo 'Running dkms autoinstall'
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
${SIGNING_PROLOGUE}
Autoinstall of module dkms_dependencies_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Building module(s)... done.${SIGNING_MESSAGE_dependencies}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_dependencies_test.ko${mod_compression_ext}
Running depmod... done.

Autoinstall on ${KERNEL_VER} succeeded for module(s) dkms_test dkms_dependencies_test.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
run_status_with_expected_output 'dkms_dependencies_test' << EOF
dkms_dependencies_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Running dkms kernel_prerm'
run_with_expected_output dkms kernel_prerm -k "${KERNEL_VER}" << EOF
dkms: removing module dkms_dependencies_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Module dkms_dependencies_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_dependencies_test.ko${mod_compression_ext}

dkms: removing module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}

Running depmod... done.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF
run_status_with_expected_output 'dkms_dependencies_test' << EOF
dkms_dependencies_test/1.0: added
EOF

echo 'Running dkms kernel_prerm again'
run_with_expected_output dkms kernel_prerm -k "${KERNEL_VER}" << EOF
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF
run_status_with_expected_output 'dkms_dependencies_test' << EOF
dkms_dependencies_test/1.0: added
EOF

echo 'Running dkms autoinstall'
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
${SIGNING_PROLOGUE}
Autoinstall of module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Building module(s)... done.${SIGNING_MESSAGE}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Autoinstall of module dkms_dependencies_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Building module(s)... done.${SIGNING_MESSAGE_dependencies}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_dependencies_test.ko${mod_compression_ext}
Running depmod... done.

Autoinstall on ${KERNEL_VER} succeeded for module(s) dkms_test dkms_dependencies_test.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
run_status_with_expected_output 'dkms_dependencies_test' << EOF
dkms_dependencies_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Running dkms autoinstall again'
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
run_status_with_expected_output 'dkms_dependencies_test' << EOF
dkms_dependencies_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Removing the test module with dependencies'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_dependencies_test -v 1.0 << EOF
Module dkms_dependencies_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_dependencies_test.ko${mod_compression_ext}
Running depmod... done.

Deleting module dkms_dependencies_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
run_status_with_expected_output 'dkms_dependencies_test' << EOF
EOF

echo 'Removing the prerequisite test module'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Deleting module dkms_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF
run_status_with_expected_output 'dkms_dependencies_test' << EOF
EOF

remove_module_source_tree /usr/src/dkms_test-1.0 /usr/src/dkms_dependencies_test-1.0

echo 'Adding test module with unsatisfied dependencies'
run_with_expected_output dkms add test/dkms_dependencies_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_dependencies_test/1.0/source -> /usr/src/dkms_dependencies_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_dependencies_test-1.0
run_status_with_expected_output 'dkms_test' << EOF
EOF
run_status_with_expected_output 'dkms_dependencies_test' << EOF
dkms_dependencies_test/1.0: added
EOF

echo 'Building the test module with unsatisfied dependencies (expected error)'
run_with_expected_error 13 dkms build -k "${KERNEL_VER}" -m dkms_dependencies_test -v 1.0 << EOF
${SIGNING_PROLOGUE}

Error! Aborting build of module dkms_dependencies_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}) due to missing BUILD_DEPENDS: dkms_test.
You may override by specifying --force.
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF
run_status_with_expected_output 'dkms_dependencies_test' << EOF
dkms_dependencies_test/1.0: added
EOF

echo 'Building the test module with unsatisfied dependencies by force'
# The module uses a symbol exported by the missing dependency
KBUILD_MODPOST_WARN=1 run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_dependencies_test -v 1.0 --force << EOF
${SIGNING_PROLOGUE}
Warning: Trying to build module dkms_dependencies_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}) despite of missing BUILD_DEPENDS: dkms_test.
Building module(s)... done.${SIGNING_MESSAGE_dependencies}
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF
run_status_with_expected_output 'dkms_dependencies_test' << EOF
dkms_dependencies_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF

echo 'Installing the test module with unsatisfied dependencies'
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_dependencies_test -v 1.0 << EOF
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_dependencies_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF
run_status_with_expected_output 'dkms_dependencies_test' << EOF
dkms_dependencies_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo "Running dkms autoinstall"
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF
run_status_with_expected_output 'dkms_dependencies_test' << EOF
dkms_dependencies_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Unbuilding the test module with unsatisfied dependencies'
run_with_expected_output dkms unbuild -k "${KERNEL_VER}" -m dkms_dependencies_test -v 1.0 << EOF
Module dkms_dependencies_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_dependencies_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF
run_status_with_expected_output 'dkms_dependencies_test' << EOF
dkms_dependencies_test/1.0: added
EOF

echo "Running dkms autoinstall (expected deferred, BUILD_DEPENDS not in DKMS)"
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
dkms_dependencies_test/1.0 autoinstall deferred: BUILD_DEPENDS not registered with DKMS: dkms_test.
Autoinstall on ${KERNEL_VER} deferred module(s) dkms_dependencies_test/1.0 due to BUILD_DEPENDS not yet registered with DKMS.
These may be provided externally or by a package not yet configured; autoinstall will retry on the next trigger.
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF
run_status_with_expected_output 'dkms_dependencies_test' << EOF
dkms_dependencies_test/1.0: added
EOF

echo 'Removing the test module with unsatisfied dependencies'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_dependencies_test -v 1.0 << EOF
Module dkms_dependencies_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
Module dkms_dependencies_test/1.0 is not built for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_dependencies_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF
run_status_with_expected_output 'dkms_dependencies_test' << EOF
EOF

remove_module_source_tree /usr/src/dkms_dependencies_test-1.0

echo 'Adding test module with circular dependencies'
set_signing_message "dkms_circular_dependencies_test" "1.0"
run_with_expected_output dkms add test/dkms_circular_dependencies_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_circular_dependencies_test/1.0/source -> /usr/src/dkms_circular_dependencies_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_circular_dependencies_test-1.0
run_status_with_expected_output 'dkms_circular_dependencies_test' << EOF
dkms_circular_dependencies_test/1.0: added
EOF

echo "Running dkms autoinstall (expected error)"
run_with_expected_error 11 dkms autoinstall -k "${KERNEL_VER}" << EOF
dkms_circular_dependencies_test/1.0 autoinstall failed due to missing dependencies: dkms_circular_dependencies_test.

Error! One or more modules failed to install during autoinstall.
Refer to previous errors for more information.
EOF
run_status_with_expected_output 'dkms_circular_dependencies_test' << EOF
dkms_circular_dependencies_test/1.0: added
EOF

echo 'Building the test module with circular dependencies (expected error)'
run_with_expected_error 13 dkms build -k "${KERNEL_VER}" -m dkms_circular_dependencies_test -v 1.0 << EOF
${SIGNING_PROLOGUE}

Error! Aborting build of module dkms_circular_dependencies_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}) due to missing BUILD_DEPENDS: dkms_circular_dependencies_test.
You may override by specifying --force.
EOF
run_status_with_expected_output 'dkms_circular_dependencies_test' << EOF
dkms_circular_dependencies_test/1.0: added
EOF

echo 'Building the test module with circular dependencies by force'
run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_circular_dependencies_test -v 1.0 --force << EOF
${SIGNING_PROLOGUE}
Warning: Trying to build module dkms_circular_dependencies_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}) despite of missing BUILD_DEPENDS: dkms_circular_dependencies_test.
Building module(s)... done.${SIGNING_MESSAGE}
EOF
run_status_with_expected_output 'dkms_circular_dependencies_test' << EOF
dkms_circular_dependencies_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF

echo 'Installing the test module with circular dependencies'
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_circular_dependencies_test -v 1.0 << EOF
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_circular_dependencies_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_circular_dependencies_test' << EOF
dkms_circular_dependencies_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Removing the test module with circular dependencies'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_circular_dependencies_test -v 1.0 << EOF
Module dkms_circular_dependencies_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_circular_dependencies_test.ko${mod_compression_ext}
Running depmod... done.

Deleting module dkms_circular_dependencies_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_circular_dependencies_test' << EOF
EOF

remove_module_source_tree /usr/src/dkms_circular_dependencies_test-1.0

echo 'Checking that the environment is clean again'
check_no_dkms_test

fi  # dependencies tests

if [[ ! $only || $only = rebuild_dependencies ]]; then

############################################################################
echo '*** Testing dkms modules with dependencies and rebuild requirements'
############################################################################

set_signing_message "dkms_dependencies_rebuild_test" "1.0"
SIGNING_MESSAGE_rebuild_dependencies="$SIGNING_MESSAGE"
set_signing_message "dkms_test" "2.0"
SIGNING_MESSAGE_updated_dependency="$SIGNING_MESSAGE"
set_signing_message "dkms_test" "1.0"

echo 'Adding the prerequisite test module'
run_with_expected_output dkms add test/dkms_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_test-1.0
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF
run_status_with_expected_output 'dkms_dependencies_rebuild_test' << EOF
EOF

echo 'Running dkms autoinstall'
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
${SIGNING_PROLOGUE}
Autoinstall of module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Building module(s)... done.${SIGNING_MESSAGE}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Autoinstall on ${KERNEL_VER} succeeded for module(s) dkms_test.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
run_status_with_expected_output 'dkms_dependencies_rebuild_test' << EOF
EOF

echo 'Adding test module with dependencies'
run_with_expected_output dkms add test/dkms_dependencies_rebuild_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_dependencies_rebuild_test/1.0/source -> /usr/src/dkms_dependencies_rebuild_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_dependencies_rebuild_test-1.0
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
run_status_with_expected_output 'dkms_dependencies_rebuild_test' << EOF
dkms_dependencies_rebuild_test/1.0: added
EOF

echo 'Running dkms autoinstall'
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
${SIGNING_PROLOGUE}
Autoinstall of module dkms_dependencies_rebuild_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Building module(s)... done.${SIGNING_MESSAGE_rebuild_dependencies}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_dependencies_rebuild_test.ko${mod_compression_ext}
Running depmod... done.

Autoinstall on ${KERNEL_VER} succeeded for module(s) dkms_test dkms_dependencies_rebuild_test.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
run_status_with_expected_output 'dkms_dependencies_rebuild_test' << EOF
dkms_dependencies_rebuild_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo ' Checking the dependency version'
run_with_expected_output cat /var/lib/dkms/dkms_dependencies_rebuild_test/kernel-"${KERNEL_VER}"-"${KERNEL_ARCH}"/.dep_dkms_test << EOF
1.0
EOF

echo 'Running dkms kernel_prerm'
run_with_expected_output dkms kernel_prerm -k "${KERNEL_VER}" << EOF
dkms: removing module dkms_dependencies_rebuild_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Module dkms_dependencies_rebuild_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_dependencies_rebuild_test.ko${mod_compression_ext}

dkms: removing module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}

Running depmod... done.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF
run_status_with_expected_output 'dkms_dependencies_rebuild_test' << EOF
dkms_dependencies_rebuild_test/1.0: added
EOF

echo 'Running dkms kernel_prerm again'
run_with_expected_output dkms kernel_prerm -k "${KERNEL_VER}" << EOF
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF
run_status_with_expected_output 'dkms_dependencies_rebuild_test' << EOF
dkms_dependencies_rebuild_test/1.0: added
EOF

echo 'Running dkms autoinstall'
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
${SIGNING_PROLOGUE}
Autoinstall of module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Building module(s)... done.${SIGNING_MESSAGE}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Autoinstall of module dkms_dependencies_rebuild_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Building module(s)... done.${SIGNING_MESSAGE_rebuild_dependencies}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_dependencies_rebuild_test.ko${mod_compression_ext}
Running depmod... done.

Autoinstall on ${KERNEL_VER} succeeded for module(s) dkms_test dkms_dependencies_rebuild_test.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
run_status_with_expected_output 'dkms_dependencies_rebuild_test' << EOF
dkms_dependencies_rebuild_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Running dkms autoinstall again'
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
run_status_with_expected_output 'dkms_dependencies_rebuild_test' << EOF
dkms_dependencies_rebuild_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Removing the prerequisite test module'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Deleting module dkms_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF
run_status_with_expected_output 'dkms_dependencies_rebuild_test' << EOF
dkms_dependencies_rebuild_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

remove_module_source_tree /usr/src/dkms_test-1.0

echo 'Adding the updated prerequisite test module'
run_with_expected_output dkms add test/dkms_test-2.0 << EOF
Creating symlink /var/lib/dkms/dkms_test/2.0/source -> /usr/src/dkms_test-2.0
EOF
check_module_source_tree_created /usr/src/dkms_test-2.0
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/2.0: added
EOF
run_status_with_expected_output 'dkms_dependencies_rebuild_test' << EOF
dkms_dependencies_rebuild_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Installing the updated prerequisite and rebuilding its dependent despite an unrelated invalid config'
# Register an unrelated built entry with an empty config so the dependency scan reads it.
invalid_scan_entry=/var/lib/dkms/dkms_invalid_scan_test/1.0
invalid_scan_build="$invalid_scan_entry/${KERNEL_VER}/${KERNEL_ARCH}/module"
mkdir -p "$invalid_scan_build"
invalid_scan_source="$(pwd -P)/test/dkms_conf_test_empty"
ln -s "$invalid_scan_source" "$invalid_scan_entry/source"

run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_test -v 2.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE_updated_dependency}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
dkms.conf: Error! No 'PACKAGE_NAME' directive specified.
dkms.conf: Error! No 'PACKAGE_VERSION' directive specified.
Errors were encountered when processing ${invalid_scan_source}/dkms.conf

Rebuilding module dkms_dependencies_rebuild_test/1.0 due to updated dependencies

Module dkms_dependencies_rebuild_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_dependencies_rebuild_test.ko${mod_compression_ext}
Running depmod... done.
Building module(s)... done.${SIGNING_MESSAGE_rebuild_dependencies}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_dependencies_rebuild_test.ko${mod_compression_ext}
Running depmod... done.
dkms.conf: Error! No 'PACKAGE_NAME' directive specified.
dkms.conf: Error! No 'PACKAGE_VERSION' directive specified.
Errors were encountered when processing ${invalid_scan_source}/dkms.conf
EOF
unlink "$invalid_scan_entry/source"
rmdir "$invalid_scan_build" "${invalid_scan_build%/module}" "$invalid_scan_entry/${KERNEL_VER}" \
    "$invalid_scan_entry" "${invalid_scan_entry%/1.0}"
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/2.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
run_status_with_expected_output 'dkms_dependencies_rebuild_test' << EOF
dkms_dependencies_rebuild_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo ' Checking the updated dependency version after the rebuild'
run_with_expected_output cat /var/lib/dkms/dkms_dependencies_rebuild_test/kernel-"${KERNEL_VER}"-"${KERNEL_ARCH}"/.dep_dkms_test << EOF
2.0
EOF

echo 'Removing the updated prerequisite test module'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_test -v 2.0 << EOF
Module dkms_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Deleting module dkms_test/2.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF
run_status_with_expected_output 'dkms_dependencies_rebuild_test' << EOF
dkms_dependencies_rebuild_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

remove_module_source_tree /usr/src/dkms_test-2.0

echo 'Adding the downgraded prerequisite test module'
run_with_expected_output dkms add test/dkms_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_test-1.0
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF
run_status_with_expected_output 'dkms_dependencies_rebuild_test' << EOF
dkms_dependencies_rebuild_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Interrupting the installation of the test module with dependencies'
dkms uninstall -k "${KERNEL_VER}" -m dkms_dependencies_rebuild_test -v 1.0 > /dev/null
# shellcheck disable=SC2016
printf '#!/bin/sh\nkill -KILL $PPID\n' > "${tmpdir}/ln"
chmod +x "${tmpdir}/ln"
if PATH="${tmpdir}:${PATH}" dkms install -k "${KERNEL_VER}" -m dkms_dependencies_rebuild_test -v 1.0 > /dev/null 2>&1; then
    echo >&2 'Error: the installation was not interrupted'
    exit 1
fi
rm "${tmpdir}/ln"
run_status_with_expected_output 'dkms_dependencies_rebuild_test' << EOF
dkms_dependencies_rebuild_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built (Original modules exist)
EOF

echo 'Building and installing the downgraded prerequisite test module and trigger rebuild of the dependent module'
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Running depmod... done.
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Rebuilding module dkms_dependencies_rebuild_test/1.0 due to updated dependencies

Undoing an install of dkms_dependencies_rebuild_test for kernel ${KERNEL_VER} (${KERNEL_ARCH}) that was interrupted.
Running depmod... done.
Module dkms_dependencies_rebuild_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
This module version was INACTIVE for this kernel.
Running depmod... done.
Building module(s)... done.${SIGNING_MESSAGE_rebuild_dependencies}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_dependencies_rebuild_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
run_status_with_expected_output 'dkms_dependencies_rebuild_test' << EOF
dkms_dependencies_rebuild_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo ' Checking the updated dependency version after the rebuild'
run_with_expected_output cat /var/lib/dkms/dkms_dependencies_rebuild_test/kernel-"${KERNEL_VER}"-"${KERNEL_ARCH}"/.dep_dkms_test << EOF
1.0
EOF

echo 'Removing the test module with dependencies'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_dependencies_rebuild_test -v 1.0 << EOF
Module dkms_dependencies_rebuild_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_dependencies_rebuild_test.ko${mod_compression_ext}
Running depmod... done.

Deleting module dkms_dependencies_rebuild_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
run_status_with_expected_output 'dkms_dependencies_rebuild_test' << EOF
EOF

echo 'Removing the downgraded prerequisite test module'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Deleting module dkms_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF
run_status_with_expected_output 'dkms_dependencies_rebuild_test' << EOF
EOF

remove_module_source_tree /usr/src/dkms_test-1.0 /usr/src/dkms_dependencies_rebuild_test-1.0

echo 'Adding test module with unsatisfied dependencies'
run_with_expected_output dkms add test/dkms_dependencies_rebuild_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_dependencies_rebuild_test/1.0/source -> /usr/src/dkms_dependencies_rebuild_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_dependencies_rebuild_test-1.0
run_status_with_expected_output 'dkms_test' << EOF
EOF
run_status_with_expected_output 'dkms_dependencies_rebuild_test' << EOF
dkms_dependencies_rebuild_test/1.0: added
EOF

echo 'Building the test module with unsatisfied dependencies (expected error)'
run_with_expected_error 13 dkms build -k "${KERNEL_VER}" -m dkms_dependencies_rebuild_test -v 1.0 << EOF
${SIGNING_PROLOGUE}

Error! Aborting build of module dkms_dependencies_rebuild_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}) due to missing BUILD_DEPENDS: dkms_test.
You may override by specifying --force.
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF
run_status_with_expected_output 'dkms_dependencies_rebuild_test' << EOF
dkms_dependencies_rebuild_test/1.0: added
EOF

echo 'Building the test module with unsatisfied dependencies by force (expected success, ignoring build dependencies)'
run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_dependencies_rebuild_test -v 1.0 --force << EOF
${SIGNING_PROLOGUE}
Warning: Trying to build module dkms_dependencies_rebuild_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}) despite of missing BUILD_DEPENDS: dkms_test.
Building module(s)... done.${SIGNING_MESSAGE_rebuild_dependencies}
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF
run_status_with_expected_output 'dkms_dependencies_rebuild_test' << EOF
dkms_dependencies_rebuild_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF

echo ' Checking there is no dependency version generated when ignoring build dependencies'
file_not_exists /var/lib/dkms/dkms_dependencies_rebuild_test/kernel-"${KERNEL_VER}"-"${KERNEL_ARCH}"/.dep_dkms_test

echo 'Installing the test module with unsatisfied dependencies'
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_dependencies_rebuild_test -v 1.0 << EOF
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_dependencies_rebuild_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF
run_status_with_expected_output 'dkms_dependencies_rebuild_test' << EOF
dkms_dependencies_rebuild_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo "Running dkms autoinstall"
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF
run_status_with_expected_output 'dkms_dependencies_rebuild_test' << EOF
dkms_dependencies_rebuild_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Unbuilding the test module with unsatisfied dependencies'
run_with_expected_output dkms unbuild -k "${KERNEL_VER}" -m dkms_dependencies_rebuild_test -v 1.0 << EOF
Module dkms_dependencies_rebuild_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_dependencies_rebuild_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF
run_status_with_expected_output 'dkms_dependencies_rebuild_test' << EOF
dkms_dependencies_rebuild_test/1.0: added
EOF

echo "Running dkms autoinstall (expected deferred, BUILD_DEPENDS not in DKMS)"
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
dkms_dependencies_rebuild_test/1.0 autoinstall deferred: BUILD_DEPENDS not registered with DKMS: dkms_test.
Autoinstall on ${KERNEL_VER} deferred module(s) dkms_dependencies_rebuild_test/1.0 due to BUILD_DEPENDS not yet registered with DKMS.
These may be provided externally or by a package not yet configured; autoinstall will retry on the next trigger.
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF
run_status_with_expected_output 'dkms_dependencies_rebuild_test' << EOF
dkms_dependencies_rebuild_test/1.0: added
EOF

echo 'Removing the test module with unsatisfied dependencies'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_dependencies_rebuild_test -v 1.0 << EOF
Module dkms_dependencies_rebuild_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
Module dkms_dependencies_rebuild_test/1.0 is not built for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_dependencies_rebuild_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF
run_status_with_expected_output 'dkms_dependencies_rebuild_test' << EOF
EOF

remove_module_source_tree /usr/src/dkms_dependencies_rebuild_test-1.0

echo 'Checking that the environment is clean again'
check_no_dkms_test

fi  # rebuild_dependencies tests

if [[ ! $only || $only = divert ]] && command -v dpkg-deb >/dev/null && command -v dpkg-divert >/dev/null; then

############################################################################
echo '*** Testing replacement of a module from a .deb package'
############################################################################

# The package has to stay intact according to dpkg, and it may get upgraded
# while its module is replaced. The upgraded module has to be put back then.

divert_package="dkms-divert-test"
divert_root="${tmpdir}/dkms_divert_test"
divert_module="/lib/modules/${KERNEL_VER}/kernel/drivers/dkms_divert_test/dkms_test.ko${mod_compression_ext}"
TEST_TMPDIRS+=("${divert_root}/")

# $1: version of the package. The module gets it as mtime, to tell them apart.
# $2: suffix of the module, for another package
install_divert_package() {
    local file
    file="${divert_root}$(readlink -f /lib/modules)/${divert_module#/lib/modules/}${2:-}"
    rm -rf "${divert_root}"
    mkdir -p "${divert_root}/DEBIAN" "${file%/*}"
    cp "${tmpdir}/dkms_divert_test.ko" "${file}"
    touch -d "@$1" "${file}"
    printf '%s\n' "Package: ${divert_package}${2:+-other}" "Version: $1" 'Architecture: all' \
        'Maintainer: DKMS <dkms@example.invalid>' 'Description: DKMS test' > "${divert_root}/DEBIAN/control"
    (cd "${divert_root}" && find . -type f -not -path './DEBIAN/*' -printf '%P\0' | xargs -0 md5sum > DEBIAN/md5sums)
    chmod -R go-w "${divert_root}"
    dpkg-deb --build "${divert_root}" "${divert_root}.deb" > /dev/null
    dpkg -i "${divert_root}.deb" > /dev/null
    rm -rf "${divert_root}" "${divert_root}.deb"
}

# $1: version of the package expected in the module
check_divert_package() {
    local output
    # If the package is not intact, that is only in the output, not in the exit status
    if ! output=$(dpkg --verify "${divert_package}" 2>&1) || [[ ${output} ]]; then
        echo >&2 "Error: package ${divert_package} is not intact"
        echo "${output}" >&2
        exit 1
    fi
    if [[ $(stat -c %Y "$(dpkg-divert --truename "${divert_path}")") != "$1" ]]; then
        echo >&2 "Error: the module of ${divert_package} is not from version $1"
        exit 1
    fi
}

echo 'Installing a package with a test module'
run_with_expected_output dkms add test/dkms_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0
EOF
set_signing_message "dkms_test" "1.0"
run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
EOF
cp "/var/lib/dkms/dkms_test/1.0/${KERNEL_VER}/${KERNEL_ARCH}/module/dkms_test.ko${mod_compression_ext}" "${tmpdir}/dkms_divert_test.ko"
dkms remove -k "${KERNEL_VER}" -m dkms_test -v 1.0 > /dev/null
remove_module_source_tree /usr/src/dkms_test-1.0
install_divert_package 1
divert_path=$(readlink -f "${divert_module%/*}")/${divert_module##*/}
check_divert_package 1

echo 'Replacing the module of the package'
run_with_expected_output dkms add test/dkms_replace_test-2.0 << EOF
Creating symlink /var/lib/dkms/dkms_replace_test/2.0/source -> /usr/src/dkms_replace_test-2.0
EOF
set_signing_message "dkms_replace_test" "2.0" "dkms_test"
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
Found pre-existing ${divert_module}, archiving for uninstallation
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_replace_test' << EOF
dkms_replace_test/2.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed (Original modules exist)
EOF
check_divert_package 1

echo 'Upgrading the package'
install_divert_package 2
check_divert_package 2
if [[ -e ${divert_module} ]]; then
    echo >&2 "Error: ${divert_module} is back"
    exit 1
fi

echo 'Putting the module of the package back'
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Restoring archived original module ${divert_module}
Running depmod... done.
EOF
check_divert_package 2
if ! [[ -e ${divert_module} ]]; then
    echo >&2 "Error: ${divert_module} was not restored"
    exit 1
fi

echo 'Replacing the module of the package at its own location'
export ADDON_MODULES_DIR="kernel/drivers/dkms_divert_test"
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Found pre-existing ${divert_module}, archiving for uninstallation
Installing ${divert_module}
Running depmod... done.
EOF
check_divert_package 2

echo 'Failing to put it back, as there is the module from another DKMS package'
mv "${divert_module}" "${tmpdir}/dkms_divert_installed.ko"
cp "${tmpdir}/dkms_divert_test.ko" "${divert_module}"
run_with_expected_error 6 dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Keeping ${divert_module}, as it cannot be identified as ours.
Restoring archived original module ${divert_module}
dpkg-divert: error: rename involves overwriting '${divert_path}' with
  different file '${divert_path}.distrib', not allowed
Warning: The original module is still in /var/lib/dkms/dkms_replace_test/original_module/${KERNEL_VER}/${KERNEL_ARCH}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Error! Failed to uninstall dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}).
Fix the cause shown above, then try again.
EOF
# Uninstalling the other package puts our module back
mv -f "${tmpdir}/dkms_divert_installed.ko" "${divert_module}"
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Finishing an uninstall that was interrupted.
Restoring archived original module ${divert_module}
Running depmod... done.
Module dkms_replace_test/2.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
EOF
unset ADDON_MODULES_DIR
check_divert_package 2

echo 'Failing to divert the module of the package'
for state in file link; do
    if [[ ${state} = file ]]; then
        echo 'not a module' > "${divert_module}.distrib"
    else
        ln -s /nonexistent "${divert_module}.distrib"
    fi
    run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Found pre-existing ${divert_module}, archiving for uninstallation
Cannot divert ${divert_path}, as ${divert_path}.distrib exists already.
Running depmod... done.

Error! Archiving '${divert_module}' failed
EOF
    rm "${divert_module}.distrib"
done
check_divert_package 2
if [[ -e /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext} ]]; then
    echo >&2 'Error: the module got installed'
    exit 1
fi
run_status_with_expected_output 'dkms_replace_test' << EOF
dkms_replace_test/2.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF

echo 'Refusing a diversion to a missing file owned by another package'
install_divert_package 3 .distrib
rm "${divert_module}.distrib"
run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Found pre-existing ${divert_module}, archiving for uninstallation
Cannot divert ${divert_path}, as ${divert_path}.distrib belongs to something else:
${divert_package}-other: ${divert_path}.distrib
Running depmod... done.

Error! Archiving '${divert_module}' failed
EOF
check_divert_package 2
dpkg --purge "${divert_package}-other" > /dev/null

echo 'Checking the other spelling of a diversion on merged /usr'
if [[ ${divert_path} = /usr/lib/* && /lib -ef /usr/lib ]]; then
    dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
    dpkg --purge "${divert_package}" > /dev/null
    mkdir -p "${divert_module%/*}"
    dpkg-divert --quiet --local --no-rename --divert "${divert_module}.distrib" --add "${divert_module}.other"
    cp "${tmpdir}/dkms_divert_test.ko" "${divert_module}.distrib"
    rc=0
    dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > "${tmpdir}/restore.log" 2>&1 || rc=$?
    if [[ ${rc} != 6 ]] || ! grep -Fq "Cannot restore ${divert_path}," "${tmpdir}/restore.log" ||
       ! cmp "${tmpdir}/dkms_divert_test.ko" "${divert_module}.distrib"; then
        cat "${tmpdir}/restore.log" >&2
        echo >&2 'Error: did not protect the other diversion'
        exit 1
    fi
    rm "${divert_module}.distrib"
    dpkg-divert --quiet --local --no-rename --remove "${divert_module}.other"
    dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
    install_divert_package 2
fi

echo 'Failing to divert it if another package has done that'
for divert_to in "${divert_path}.distrib" "${divert_path}.other"; do
    # The module of a package stays in place if it is this package that diverts it
    dpkg-divert --quiet --package "${divert_package}" --divert "${divert_to}" --no-rename --add "${divert_path}"
    for _ in 1 2; do
        run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Found pre-existing ${divert_module}, archiving for uninstallation
Cannot divert ${divert_path}, as ${divert_package} has diverted it already.
Running depmod... done.

Error! Archiving '${divert_module}' failed
EOF
    done
    dpkg-divert --quiet --package "${divert_package}" --divert "${divert_to}" --no-rename --remove "${divert_path}"
    check_divert_package 2

    # It can also do that after dkms has looked. The next command must not take it for ours.
    # shellcheck disable=SC2016
    create_failing_command dpkg-divert '*--add*' "$(command -v dpkg-divert) --package ${divert_package} --divert ${divert_to} --no-rename --add ${divert_path}"'; kill -KILL $PPID; exit 1'
    if PATH="${tmpdir}:${PATH}" dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null 2>&1; then
        echo >&2 'Error: the installation was not interrupted'
        exit 1
    fi
    rm "${tmpdir}/dpkg-divert"
    dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
    if [[ $(dpkg-divert --listpackage "${divert_path}") != "${divert_package}" || -e /var/lib/dkms/dkms_replace_test/original_module ]]; then
        echo >&2 "Error: the diversion was not kept, or something was left behind"
        exit 1
    fi
    dpkg-divert --quiet --package "${divert_package}" --divert "${divert_to}" --no-rename --remove "${divert_path}"
    check_divert_package 2
done

echo 'Failing to ask dpkg for the package of the module'
create_failing_command dpkg-query '-S*' 'exit 2'
PATH="${tmpdir}:${PATH}" run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Found pre-existing ${divert_module}, archiving for uninstallation
dpkg-query: simulated error
Running depmod... done.

Error! Archiving '${divert_module}' failed
EOF
rm "${tmpdir}/dpkg-query"
check_divert_package 2
run_status_with_expected_output 'dkms_replace_test' << EOF
dkms_replace_test/2.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF

echo 'Failing to put the module of the package back'
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Found pre-existing ${divert_module}, archiving for uninstallation
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
EOF
archived_module="/var/lib/dkms/dkms_replace_test/original_module/${KERNEL_VER}/${KERNEL_ARCH}/dkms_test.ko${mod_compression_ext}"
create_failing_command dpkg-divert '--listpackage*' 'exit 2'
PATH="${tmpdir}:${PATH}" run_with_expected_error 6 dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
dpkg-divert: simulated error
Warning: The original module is still in ${archived_module}
Running depmod... done.

Error! Failed to uninstall dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}).
Fix the cause shown above, then try again.
EOF
rm "${tmpdir}/dpkg-divert"
echo 'not a module' > "${divert_module}"
run_with_expected_error 6 dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Finishing an uninstall that was interrupted.
Restoring archived original module ${divert_module}
dpkg-divert: error: rename involves overwriting '${divert_path}' with
  different file '${divert_path}.distrib', not allowed
Warning: The original module is still in ${archived_module}
Running depmod... done.

Error! Failed to uninstall dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}).
Fix the cause shown above, then try again.
EOF
rm "${divert_module}"
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Finishing an uninstall that was interrupted.
Restoring archived original module ${divert_module}
Running depmod... done.
Module dkms_replace_test/2.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
EOF
check_divert_package 2

echo 'Undoing an interrupted installation when there is another module in that place'
interrupt_diverting() {
    # shellcheck disable=SC2016
    create_failing_command cp '*' 'kill -KILL $PPID; exit 1'
    if PATH="${tmpdir}:${PATH}" dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null 2>&1; then
        echo >&2 'Error: the installation was not interrupted'
        exit 1
    fi
    rm "${tmpdir}/cp"
    # Now there is none
    if [[ -e ${divert_module} || ! -e ${divert_module}.distrib ]]; then
        echo >&2 "Error: ${divert_module} was not diverted"
        exit 1
    fi
}
interrupt_diverting
# For example one that another DKMS package has put back
echo 'not a module' > "${divert_module}"
run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Undoing an install of dkms_replace_test for kernel ${KERNEL_VER} (${KERNEL_ARCH}) that was interrupted.
Restoring archived original module ${divert_module}
dpkg-divert: error: rename involves overwriting '${divert_path}' with
  different file '${divert_path}.distrib', not allowed
Warning: The original module is still in ${archived_module}
Running depmod... done.

Error! Cannot undo a previous install that is incomplete.
Fix the cause shown above, then try again.
EOF
rm "${divert_module}"
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Undoing an install of dkms_replace_test for kernel ${KERNEL_VER} (${KERNEL_ARCH}) that was interrupted.
Restoring archived original module ${divert_module}
Running depmod... done.
Module dkms_replace_test/2.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
EOF
check_divert_package 2

echo 'Undoing an interrupted installation when there is nothing to install'
cp -R /usr/src/dkms_replace_test-2.0 /usr/src/dkms_replace_test-3.0
sed -i 's/"2.0"/"3.0"/' /usr/src/dkms_replace_test-3.0/{dkms.conf,dkms_test.c}
echo 'BUILD_EXCLUSIVE_KERNEL="^none$"' >> /usr/src/dkms_replace_test-3.0/dkms.conf
dkms add -m dkms_replace_test -v 3.0 > /dev/null
interrupt_diverting
dkms autoinstall -k "${KERNEL_VER}" > /dev/null 2>&1
check_divert_package 2
if [[ ! -e ${divert_module} || -e ${archived_module%/*} ]]; then
    echo >&2 "Error: ${divert_module} was not restored"
    exit 1
fi
dkms remove -m dkms_replace_test -v 3.0 --all > /dev/null
rm -r /usr/src/dkms_replace_test-3.0

echo 'Removing the diversion while the module is replaced'
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Found pre-existing ${divert_module}, archiving for uninstallation
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
EOF
dpkg-divert --quiet --package dkms --rename --remove "${divert_path}"
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
EOF
check_divert_package 2
# If the module is not back then, there is no way to tell if it is the one that is still
# there. Our own one has to stay in place until the user has decided that.
for state in moved replaced deleted; do
    installed_module="/lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}"
    if [[ ${state} = replaced ]]; then
        export ADDON_MODULES_DIR="kernel/drivers/dkms_divert_test"
        installed_module="${divert_module}"
    fi
    dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
    dpkg-divert --quiet --package dkms --no-rename --remove "${divert_path}"
    for result in "Before uninstall, this module version was ACTIVE on this kernel.
Deleting ${installed_module}" "Finishing an uninstall that was interrupted."; do
        run_with_expected_error 6 dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
${result}
Cannot restore ${divert_path}, as somebody has removed its diversion, but ${divert_path}.distrib is still there.
If that is the original module, rename it to ${divert_path}. Otherwise move it away.
Warning: The original module is still in ${archived_module}
Running depmod... done.

Error! Failed to uninstall dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}).
Fix the cause shown above, then try again.
EOF
        if [[ ! -e ${installed_module} || $(stat -c %Y "${divert_module}.distrib") != 2 ]]; then
            echo >&2 "Error: ${installed_module} or ${divert_module}.distrib was deleted"
            exit 1
        fi
    done
    restore_warning=
    if [[ ${state} = deleted ]]; then
        rm "${divert_module}.distrib"
        restore_warning="Warning: Cannot restore ${divert_path}, as it is gone. Reinstall ${divert_package} to get it back.
"
    else
        mv "${divert_module}.distrib" "${divert_module}"
    fi
    run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Finishing an uninstall that was interrupted.
${restore_warning}Running depmod... done.
Module dkms_replace_test/2.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
EOF
    unset ADDON_MODULES_DIR
    if [[ ${state} = deleted ]]; then
        if [[ -e ${divert_module} ]]; then
            echo >&2 "Error: there is another ${divert_module} now"
            exit 1
        fi
        install_divert_package 2
    fi
    check_divert_package 2
    if [[ -e /var/lib/dkms/dkms_replace_test/original_module ]]; then
        echo >&2 'Error: something was left behind'
        exit 1
    fi
done

echo 'Keeping the module of another package that looks like a diverted one'
dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
dpkg-divert --quiet --package dkms --rename --remove "${divert_path}"
dpkg --purge "${divert_package}" > /dev/null
install_divert_package 3 .distrib
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
if ! output=$(dpkg --verify "${divert_package}-other" 2>&1) || [[ ${output} || -e ${divert_module} ]]; then
    echo >&2 "Error: ${divert_module}.distrib is not intact, or was copied"
    echo "${output}" >&2
    exit 1
fi
dpkg --purge "${divert_package}-other" > /dev/null
install_divert_package 2

echo 'Keeping a diversion that has another destination now'
dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
dpkg-divert --quiet --package dkms --rename --remove "${divert_path}"
dpkg-divert --quiet --package dkms --divert "${divert_path}.other" --rename --add "${divert_path}"
echo 'not a module' > "${divert_module}.distrib"
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
check_divert_package 2
if [[ $(dpkg-divert --truename "${divert_path}") != "${divert_path}.other" || -e ${divert_module} ||
      $(cat "${divert_module}.distrib") != 'not a module' ]]; then
    echo >&2 "Error: the diversion or ${divert_module}.distrib was not kept"
    exit 1
fi
rm "${divert_module}.distrib"
dpkg-divert --quiet --package dkms --divert "${divert_path}.other" --rename --remove "${divert_path}"
check_divert_package 2

echo 'Replacing a module that is in the place of a diverted one'
# For example the one from another DKMS package
dpkg-divert --quiet --package dkms --rename --add "${divert_path}"
cp "${tmpdir}/dkms_divert_test.ko" "${divert_module}"
touch -d '@3' "${divert_module}"
export ADDON_MODULES_DIR="kernel/drivers/dkms_divert_test"
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Found pre-existing ${divert_module}, archiving for uninstallation
Installing ${divert_module}
Running depmod... done.
EOF
check_divert_package 2
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting ${divert_module}
Restoring archived original module ${divert_module}
Running depmod... done.
EOF
unset ADDON_MODULES_DIR
check_divert_package 2
if [[ $(stat -c %Y "${divert_module}") != 3 ]]; then
    echo >&2 "Error: ${divert_module} is not the one that was replaced"
    exit 1
fi
rm "${divert_module}"
dpkg-divert --quiet --package dkms --rename --remove "${divert_path}"
check_divert_package 2

echo 'Removing the package while its module is replaced'
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Found pre-existing ${divert_module}, archiving for uninstallation
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
EOF
dpkg --purge "${divert_package}" > /dev/null
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
EOF

divert_module="/lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}"

echo 'Restoring a link to a module that only looks like a diverted one'
mkdir -p "${divert_module%/*}"
cp "${tmpdir}/dkms_divert_test.ko" "${tmpdir}/${divert_module##*/}.distrib"
ln -s "${tmpdir}/${divert_module##*/}.distrib" "${divert_module}"
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Found pre-existing ${divert_module}, archiving for uninstallation
Installing ${divert_module}
Running depmod... done.
EOF
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
if [[ $(readlink "${divert_module}") != "${tmpdir}/${divert_module##*/}.distrib" ]]; then
    echo >&2 "Error: ${divert_module} was not restored"
    exit 1
fi
cmp "${tmpdir}/dkms_divert_test.ko" "${tmpdir}/${divert_module##*/}.distrib"
rm "${divert_module}" "${tmpdir}/${divert_module##*/}.distrib"

echo 'Keeping a module of the package that is identical to the built one'
cp "/var/lib/dkms/dkms_replace_test/2.0/${KERNEL_VER}/${KERNEL_ARCH}/module/${divert_module##*/}" "${tmpdir}/dkms_divert_test.ko"
install_divert_package 3
divert_path=$(readlink -f "${divert_module%/*}")/${divert_module##*/}
run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Module ${divert_module} already installed at version 2.0, override by specifying --force

Error! Installation aborted.
EOF
check_divert_package 3

echo 'Keeping it if it was installed after an older version was interrupted'
# Older versions did not write down which modules they copied
mkdir -p "${archived_module%/*}"
echo "${divert_module}" > "${archived_module}.origin"
touch -d '1 minute ago' "${archived_module}.origin"
divert_version=$(date +%s)
install_divert_package "${divert_version}"
run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF

Error! An earlier install of dkms_replace_test was interrupted. It may have left these modules behind:
${divert_module}
Delete them if it did, and try again. If they are from something else, specify --force to keep them.
EOF
check_divert_package "${divert_version}"
run_with_expected_output dkms install --force -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Undoing an install of dkms_replace_test for kernel ${KERNEL_VER} (${KERNEL_ARCH}) that was interrupted.
Running depmod... done.
Found pre-existing ${divert_module}, archiving for uninstallation
Installing ${divert_module}
Running depmod... done.
EOF
check_divert_package "${divert_version}"

echo 'Keeping it if the uninstallation is interrupted when it is back'
# shellcheck disable=SC2016
create_failing_command dpkg-divert '*--remove*' "$(command -v dpkg-divert)"' "$@"; kill -KILL $PPID; exit 1'
rm "${divert_module}"
if PATH="${tmpdir}:${PATH}" dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null 2>&1; then
    echo >&2 'Error: the uninstallation was not interrupted'
    exit 1
fi
rm "${tmpdir}/dpkg-divert"
dkms remove -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
check_divert_package "${divert_version}"
dpkg --purge "${divert_package}" > /dev/null
if ! output=$(dpkg-divert --list '*/dkms_test.ko*' 2>&1) || [[ ${output} ]]; then
    echo >&2 'Error: a diversion was left behind'
    echo "${output}" >&2
    exit 1
fi

rm -f "${tmpdir}/dkms_divert_test.ko"
remove_module_source_tree /usr/src/dkms_replace_test-2.0

echo 'Checking that the environment is clean again'
check_no_dkms_test

fi  # divert tests

if [[ ! $only || $only = replace ]]; then

############################################################################
echo '*** Testing replacement of a pre-existing module'
############################################################################

# This feature is intended to replace modules that are shipped with the
# kernel image by a newer version, not for supporting different dkms
# modules with conflicting module names.
# Only for this test the to-be-replaced module is also a dkms module.

echo 'Adding, building and installing the to-be-replaced test module'
run_with_expected_output dkms add test/dkms_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_test-1.0
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

set_signing_message "dkms_test" "1.0"
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Adding, building and installing the replacement test module'
run_with_expected_output dkms add test/dkms_replace_test-2.0 << EOF
Creating symlink /var/lib/dkms/dkms_replace_test/2.0/source -> /usr/src/dkms_replace_test-2.0
EOF
check_module_source_tree_created /usr/src/dkms_replace_test-2.0
run_status_with_expected_output 'dkms_replace_test' << EOF
dkms_replace_test/2.0: added
EOF

set_signing_message "dkms_replace_test" "2.0" "dkms_test"
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
Found pre-existing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}, archiving for uninstallation
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_replace_test' << EOF
dkms_replace_test/2.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed (Original modules exist)
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed (Differences between built and installed modules)
EOF

echo 'Unbuilding the replacement test module'
run_with_expected_output dkms unbuild -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Restoring archived original module /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_replace_test' << EOF
dkms_replace_test/2.0: added
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

replaced_module="/lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}"
archived_module="/var/lib/dkms/dkms_replace_test/original_module/${KERNEL_VER}/${KERNEL_ARCH}/dkms_test.ko${mod_compression_ext}"
active_link="/var/lib/dkms/dkms_replace_test/kernel-${KERNEL_VER}-${KERNEL_ARCH}"
built_module="/var/lib/dkms/dkms_replace_test/2.0/${KERNEL_VER}/${KERNEL_ARCH}/module/dkms_test.ko${mod_compression_ext}"

echo 'Failing to install the replacement test module'
dkms build -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
create_failing_command cp "*\\ ${replaced_module}.dkms-new-*"
PATH="${tmpdir}:${PATH}" run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Found pre-existing ${replaced_module}, archiving for uninstallation
Installing ${replaced_module}
cp: simulated error
Running depmod... done.

Error! Copying '/var/lib/dkms/dkms_replace_test/2.0/${KERNEL_VER}/${KERNEL_ARCH}/module/dkms_test.ko${mod_compression_ext}' failed
EOF
rm "${tmpdir}/cp"
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Failing to list the installed replacement test module'
installed_list="${built_module%/module/*}/.installed_modules"
create_failing_command sed '/^temporary\ /d*\ /d\ *'
PATH="${tmpdir}:${PATH}" run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Found pre-existing ${replaced_module}, archiving for uninstallation
Installing ${replaced_module}
sed: simulated error
Restoring archived original module ${replaced_module}
Running depmod... done.

Error! Cannot write to ${installed_list}
EOF
rm "${tmpdir}/sed"
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Failing to mark the replacement test module as installed'
create_failing_command ln "*${active_link##*/}"
PATH="${tmpdir}:${PATH}" run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Found pre-existing ${replaced_module}, archiving for uninstallation
Installing ${replaced_module}
ln: simulated error
Restoring archived original module ${replaced_module}
Running depmod... done.

Error! Creating '${active_link}' failed
EOF
rm "${tmpdir}/ln"
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Installing the replacement test module after the installation was interrupted'
# None of these are from dkms
other_link="/lib/modules/${KERNEL_VER}/dkms_test_link.ko${mod_compression_ext}"
ln -s "${built_module}" "${other_link}"
echo 'another file' > "${replaced_module}.new"
interrupt_replace_test() {
    # The next dkms can be run with another locale
    create_localized_stat
    # shellcheck disable=SC2016
    create_failing_command ln "*${active_link##*/}" 'kill -KILL $PPID; exit 1'
    if PATH="${tmpdir}:${PATH}" dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null 2>&1; then
        echo >&2 'Error: the installation was not interrupted'
        exit 1
    fi
    rm "${tmpdir}/ln" "${tmpdir}/stat"
    cmp "${built_module}" "${replaced_module}"
}
interrupt_replace_test
create_failing_command mv "*\\ ${replaced_module}"
PATH="${tmpdir}:${PATH}" run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Undoing an install of dkms_replace_test for kernel ${KERNEL_VER} (${KERNEL_ARCH}) that was interrupted.
Restoring archived original module ${replaced_module}
mv: simulated error
Warning: The original module is still in ${archived_module}
Running depmod... done.

Error! Cannot undo a previous install that is incomplete.
Fix the cause shown above, then try again.
EOF
rm "${tmpdir}/mv"
# There is always one
cmp "${built_module}" "${replaced_module}"
# If undoing it gets interrupted before depmod, that still has to run
# shellcheck disable=SC2016
create_failing_command rm '*/.installing' "$(command -v rm)"' "$@"; kill -KILL $PPID; exit 1'
if PATH="${tmpdir}:${PATH}" dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null 2>&1; then
    echo >&2 'Error: undoing the installation was not interrupted'
    exit 1
fi
rm "${tmpdir}/rm"
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Running depmod... done.
Module dkms_replace_test/2.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
EOF
interrupt_replace_test
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Undoing an install of dkms_replace_test for kernel ${KERNEL_VER} (${KERNEL_ARCH}) that was interrupted.
Restoring archived original module ${replaced_module}
Running depmod... done.
Found pre-existing ${replaced_module}, archiving for uninstallation
Installing ${replaced_module}
Running depmod... done.
EOF
if [[ $(cat "${replaced_module}.new") != 'another file' ]]; then
    echo >&2 "Error: ${replaced_module}.new was overwritten"
    exit 1
fi

echo 'Installing it after an installation with an older version was interrupted'
# Older versions did not write down which modules they copied
rm "${active_link}"
run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF

Error! An earlier install of dkms_replace_test was interrupted. It may have left these modules behind:
${replaced_module}
Delete them if it did, and try again. If they are from something else, specify --force to keep them.
EOF
for pattern in '*.origin' '*.origin\ *'; do
    create_failing_command find "${pattern}"
    PATH="${tmpdir}:${PATH}" run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
find: simulated error

Error! Cannot undo a previous install that is incomplete.
EOF
    rm "${tmpdir}/find"
done
cmp "${built_module}" "${replaced_module}"
rm "${replaced_module}"
# They write the path as it is in dkms.conf
sed -i 's#.*/#&/#' "${archived_module}.origin"
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Undoing an install of dkms_replace_test for kernel ${KERNEL_VER} (${KERNEL_ARCH}) that was interrupted.
Restoring archived original module ${replaced_module}
Running depmod... done.
Found pre-existing ${replaced_module}, archiving for uninstallation
Installing ${replaced_module}
Running depmod... done.
EOF

echo 'Uninstalling it after the installation was interrupted'
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
interrupt_replace_test
for failing in 'rm *.dkms-new-*' 'sha256sum *' 'find *.origin' 'head *.origin'; do
    create_failing_command "${failing%% *}" "${failing#* }"
    PATH="${tmpdir}:${PATH}" run_with_expected_error 6 dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Undoing an install of dkms_replace_test for kernel ${KERNEL_VER} (${KERNEL_ARCH}) that was interrupted.
${failing%% *}: simulated error
Running depmod... done.

Error! Cannot undo a previous install that is incomplete.
Fix the cause shown above, then try again.
EOF
    rm "${tmpdir}/${failing%% *}"
done
# After a power loss, it can be empty
cp -p "${replaced_module}" "${tmpdir}/same_mtime"
: > "${replaced_module}"
touch -r "${tmpdir}/same_mtime" "${replaced_module}"
rm "${tmpdir}/same_mtime"
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Undoing an install of dkms_replace_test for kernel ${KERNEL_VER} (${KERNEL_ARCH}) that was interrupted.
Restoring archived original module ${replaced_module}
Running depmod... done.
Module dkms_replace_test/2.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Running depmod if dkms was interrupted before that'
for state in installed autoinstalled uninstalled refused; do
    [[ ${state} = *installed && ${state} != uninstalled ]] && command=install || command=uninstall
    # shellcheck disable=SC2016
    create_failing_command rm '*/.installing' "$(command -v rm)"' "$@"; kill -KILL $PPID; exit 1'
    if PATH="${tmpdir}:${PATH}" dkms "${command}" -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null 2>&1; then
        echo >&2 "Error: the ${command} was not interrupted"
        exit 1
    fi
    rm "${tmpdir}/rm"
    case "${state}" in
        installed)
            run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Running depmod... done.
Module dkms_replace_test/2.0 already installed on kernel ${KERNEL_VER} (${KERNEL_ARCH}), skip. You may override by specifying --force.
EOF
            dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
            ;;
        autoinstalled)
            run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
Running depmod... done.
EOF
            ;;
        uninstalled)
            run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Running depmod... done.
Module dkms_replace_test/2.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
EOF
            dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
            ;;
        refused)
            # An installation that does not get far has to do this, too
            printf '#!/bin/sh\nexit 1\n' > /usr/src/dkms_replace_test-2.0/fail.sh
            chmod +x /usr/src/dkms_replace_test-2.0/fail.sh
            echo 'PRE_INSTALL="fail.sh"' >> /usr/src/dkms_replace_test-2.0/dkms.conf
            run_with_expected_error 101 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Running depmod... done.
Running the pre_install script:

Error! pre_install failed, aborting install.
You may override by specifying --force.
EOF
            sed -i '/^PRE_INSTALL=/d' /usr/src/dkms_replace_test-2.0/dkms.conf
            rm /usr/src/dkms_replace_test-2.0/fail.sh
            ;;
    esac
    if [[ -e /var/lib/dkms/depmod-pending-${KERNEL_VER}-${KERNEL_ARCH} ]]; then
        echo >&2 'Error: depmod did run, but it is still marked as pending'
        exit 1
    fi
done
touch "/var/lib/dkms/depmod-pending-${KERNEL_VER}-${KERNEL_ARCH}"
run_with_expected_output dkms match --templatekernel=fake_kernel -k "${KERNEL_VER}" << EOF
Running depmod... done.

Matching modules in kernel: ${KERNEL_VER} (${KERNEL_ARCH})
to the configuration of kernel: fake_kernel (${KERNEL_ARCH})

There is nothing to be done for this match.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Installing and uninstalling it while depmod fails'
# It is not run without modules.dep
depmod "${KERNEL_VER}"
create_failing_command depmod '*'
PATH="${tmpdir}:${PATH}" run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Found pre-existing ${replaced_module}, archiving for uninstallation
Installing ${replaced_module}
Running depmod...(bad exit status: 1)
Failed command:
do_depmod ${KERNEL_VER}
Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting ${replaced_module}
Restoring archived original module ${replaced_module}
Running depmod...(bad exit status: 1)
Failed command:
do_depmod ${KERNEL_VER}

Error! Problems with depmod detected. Automatically uninstalling this module.
Install Failed (depmod problems). Module rolled back to built state.
EOF
PATH="${tmpdir}:${PATH}" run_with_expected_error 1 dkms autoinstall -k "${KERNEL_VER}" << EOF
Running depmod...(bad exit status: 1)
Failed command:
do_depmod ${KERNEL_VER}
EOF
rm "${tmpdir}/depmod"
# If it fails for one kernel, that is not hidden by the next one
if dkms install -k "${KERNEL_VER}-other" -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null 2>&1; then
    echo >&2 'Error: the installation for the first kernel did not fail'
    exit 1
fi
create_failing_command depmod '*'
touch "/var/lib/dkms/depmod-pending-${KERNEL_VER}-${KERNEL_ARCH}"
PATH="${tmpdir}:${PATH}" run_with_expected_error 1 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Running depmod...(bad exit status: 1)
Failed command:
do_depmod ${KERNEL_VER}
Module dkms_replace_test/2.0 already installed on kernel ${KERNEL_VER} (${KERNEL_ARCH}), skip. You may override by specifying --force.
EOF
# This does not keep it from being uninstalled, as it may be the cause
PATH="${tmpdir}:${PATH}" run_with_expected_error 1 dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Running depmod...(bad exit status: 1)
Failed command:
do_depmod ${KERNEL_VER}
Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting ${replaced_module}
Restoring archived original module ${replaced_module}
Running depmod...(bad exit status: 1)
Failed command:
do_depmod ${KERNEL_VER}
EOF
# It goes on with the next kernel, but still fails
PATH="${tmpdir}:${PATH}" run_with_expected_error 1 dkms uninstall -k "${KERNEL_VER}" -k "${KERNEL_VER}-other" -m dkms_replace_test -v 2.0 << EOF
Running depmod...(bad exit status: 1)
Failed command:
do_depmod ${KERNEL_VER}
Module dkms_replace_test/2.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Module dkms_replace_test/2.0 is not installed for kernel ${KERNEL_VER}-other (${KERNEL_ARCH}). Skipping...
EOF
rm "${tmpdir}/depmod"
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Running depmod... done.
Module dkms_replace_test/2.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Uninstalling it after another path of the modules directory was configured'
for state in recorded unrecorded; do
    dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
    # Older versions did not write down what they installed
    [[ ${state} = recorded ]] || rm -f "${built_module%/module/*}/.installed_modules"
    ln -s /lib/modules "${tmpdir}/modules"
    echo "install_tree=\"${tmpdir}/modules\"" > /etc/dkms/framework.conf.d/dkms_test_framework.conf
    dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
    rm "${tmpdir}/modules" /etc/dkms/framework.conf.d/dkms_test_framework.conf
    run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
    if [[ -e ${archived_module%/*} ]]; then
        echo >&2 "Error: ${archived_module} was not restored"
        exit 1
    fi
done

echo 'Installing it after an installation with symlink_modules was interrupted'
echo 'symlink_modules="yes"' > /etc/dkms/framework.conf.d/dkms_test_framework.conf
interrupt_replace_test
create_failing_command readlink "${replaced_module}"
PATH="${tmpdir}:${PATH}" run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Undoing an install of dkms_replace_test for kernel ${KERNEL_VER} (${KERNEL_ARCH}) that was interrupted.
readlink: simulated error
Running depmod... done.

Error! Cannot undo a previous install that is incomplete.
Fix the cause shown above, then try again.
EOF
rm "${tmpdir}/readlink"
# It does not matter whether the modules were written down
rm "${archived_module%/*}/.installing"
create_failing_command stat "*${replaced_module}"
PATH="${tmpdir}:${PATH}" run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
stat: simulated error

Error! Cannot undo a previous install that is incomplete.
EOF
rm "${tmpdir}/stat"
create_failing_command mv "*\\ ${replaced_module}"
PATH="${tmpdir}:${PATH}" run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Undoing an install of dkms_replace_test for kernel ${KERNEL_VER} (${KERNEL_ARCH}) that was interrupted.
Restoring archived original module ${replaced_module}
mv: simulated error
Warning: The original module is still in ${archived_module}
Running depmod... done.

Error! Cannot undo a previous install that is incomplete.
Fix the cause shown above, then try again.
EOF
rm "${tmpdir}/mv"
# There is always one
cmp "${built_module}" "${replaced_module}"
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Undoing an install of dkms_replace_test for kernel ${KERNEL_VER} (${KERNEL_ARCH}) that was interrupted.
Restoring archived original module ${replaced_module}
Running depmod... done.
Found pre-existing ${replaced_module}, archiving for uninstallation
Installing ${replaced_module}
Running depmod... done.
EOF
if [[ $(readlink "${replaced_module}") != "${built_module}" ]]; then
    echo >&2 "Error: ${replaced_module} is not a link to ${built_module}"
    exit 1
fi

echo 'Keeping a file that has replaced a link of its own'
# Not even if it is empty, or has the target of the link in it
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
for content in "" "${built_module}"; do
    interrupt_replace_test
    touch "${tmpdir}/reference"
    touch -h -r "${replaced_module}" "${tmpdir}/reference"
    rm "${replaced_module}"
    [[ ! ${content} ]] && : > "${replaced_module}" || echo "${content}" > "${replaced_module}"
    touch -r "${tmpdir}/reference" "${replaced_module}"
    dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
    if [[ ! -f ${replaced_module} || $(cat "${replaced_module}") != "${content}" || ! -f ${archived_module}.old ]]; then
        echo >&2 "Error: ${replaced_module} or the original module was lost"
        exit 1
    fi
    mv "${archived_module}.old" "${replaced_module}"
done
rm "${tmpdir}/reference"
dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null

echo 'Uninstalling it after an older version has archived a link of its own'
rm "${installed_list}"
mkdir "${archived_module%/*}/collisions"
mv "${archived_module}" "${archived_module}.origin" "${archived_module%/*}/collisions"
ln -s "${built_module}" "${archived_module}"
# This can be the same directory with another name
echo "$(readlink -f "${replaced_module%/*}")/${replaced_module##*/}" > "${archived_module}.origin"
# shellcheck disable=SC2016
create_failing_command readlink "${archived_module}" 'rm "$0"; exit 1'
if PATH="${tmpdir}:${PATH}" dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null 2>&1; then
    echo >&2 'Error: a failing readlink was ignored'
    exit 1
fi
rm -f "${tmpdir}/readlink"
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
if [[ -L ${replaced_module} || -e ${archived_module%/*} ]]; then
    echo >&2 "Error: ${replaced_module} was not restored"
    exit 1
fi
if [[ $(readlink "${other_link}") != "${built_module}" ]]; then
    echo >&2 "Error: ${other_link} was deleted"
    exit 1
fi
rm "${other_link}"

echo 'Undoing an installation after an older version has archived a link of its own'
mkdir -p "${archived_module%/*}"
ln -s "${built_module}" "${archived_module}"
echo "${replaced_module}" > "${archived_module}.origin"
echo "older ${replaced_module}" > "${archived_module%/*}/.installing"
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
if [[ -L ${replaced_module} || -e ${archived_module%/*} ]]; then
    echo >&2 "Error: the link to ${built_module} was not deleted"
    exit 1
fi
# Any other link is not one of its own, also if none of the directories is there now
other_module="/lib/modules/${KERNEL_VER}/no_such_directory/${replaced_module##*/}"
mkdir -p "${archived_module%/*}"
ln -s "${built_module}" "${archived_module}"
echo "${other_module}" > "${archived_module}.origin"
echo "older ${other_module/no_such/another}" > "${archived_module%/*}/.installing"
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
if [[ $(readlink "${other_module}") != "${built_module}" ]]; then
    echo >&2 "Error: ${other_module} was not restored"
    exit 1
fi
rm -r "${other_module%/*}"

echo 'Installing it in the place of a link to the built module'
mv "${replaced_module}" "${tmpdir}/original_module"
ln -s "${built_module}" "${replaced_module}"
# This is the same path
ADDON_MODULES_DIR="${expected_dest_loc/\//\/\/}/" \
    run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Found pre-existing ${replaced_module}, archiving for uninstallation
Installing ${replaced_module}
Running depmod... done.
EOF
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
if [[ $(readlink "${replaced_module}") != "${built_module}" ]]; then
    echo >&2 "Error: the link to ${built_module} was not restored"
    exit 1
fi
rm "${replaced_module}"
# Nothing is left behind if this gets interrupted, also if there was no other module
interrupt_replacing() {
    # shellcheck disable=SC2016
    create_failing_command "$1" "$2" \
        'if [ "${0##*/}" = cp ]; then for file; do :; done; echo incomplete > "$file"; fi; kill -KILL $PPID; exit 1'
    if PATH="${tmpdir}:${PATH}" dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null 2>&1; then
        echo >&2 'Error: the installation was not interrupted'
        exit 1
    fi
    rm "${tmpdir}/$1"
}
interrupt_replacing cp "*\\ ${replaced_module}.dkms-new-*"
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
if compgen -G "${replaced_module}.dkms-new-*" > /dev/null; then
    echo >&2 "Error: temporary copy remains next to ${replaced_module}"
    exit 1
fi
mkdir -p "${replaced_module%/*}"
mv "${tmpdir}/original_module" "${replaced_module}"
dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
rm /etc/dkms/framework.conf.d/dkms_test_framework.conf

echo 'Interrupting the restoration of the original module'
original_sum=$(sha256sum < "${archived_module}")
interrupt_copying() {
    # shellcheck disable=SC2016
    create_failing_command cp '*/original_module/*' 'for file; do :; done; echo incomplete > "$file"; kill -KILL $PPID; exit 1'
    if PATH="${tmpdir}:${PATH}" dkms "$1" -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null 2>&1; then
        echo >&2 "Error: dkms $1 was not interrupted"
        exit 1
    fi
    rm "${tmpdir}/cp"
}
interrupt_copying uninstall
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
if [[ $(sha256sum < "${replaced_module}") != "${original_sum}" ]] || compgen -G "${replaced_module}.dkms-new-*" > /dev/null; then
    echo >&2 "Error: ${replaced_module} was not restored"
    exit 1
fi

echo 'Interrupting the archiving of the original module'
interrupt_copying install
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
if [[ $(sha256sum < "${replaced_module}") != "${original_sum}" || -e ${archived_module%/*} ]]; then
    echo >&2 "Error: the installation was not undone"
    exit 1
fi
interrupt_copying install
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Undoing an install of dkms_replace_test for kernel ${KERNEL_VER} (${KERNEL_ARCH}) that was interrupted.
Running depmod... done.
Found pre-existing ${replaced_module}, archiving for uninstallation
Installing ${replaced_module}
Running depmod... done.
EOF
if [[ $(sha256sum < "${archived_module}") != "${original_sum}" ]] || compgen -G "${archived_module}.dkms-new-*" > /dev/null; then
    echo >&2 "Error: ${replaced_module} was not archived"
    exit 1
fi

echo 'Interrupting the replacement of the original module'
# There is always one
for failing in "cp *\\ ${replaced_module}.dkms-new-*" "mv *\\ ${replaced_module}"; do
    dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
    interrupt_replacing "${failing%% *}" "${failing#* }"
    if [[ $(sha256sum < "${replaced_module}") != "${original_sum}" ]]; then
        echo >&2 "Error: ${replaced_module} is not the original one"
        exit 1
    fi
    dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
    if [[ $(sha256sum < "${replaced_module}") != "${original_sum}" ]] || compgen -G "${replaced_module}.dkms-new-*" > /dev/null; then
        echo >&2 "Error: the installation was not undone"
        exit 1
    fi
    dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
done

echo 'Installing another DKMS package after the restoration was interrupted'
# The other package would clean this up if it was installed already
dkms uninstall -k "${KERNEL_VER}" -m dkms_test -v 1.0 > /dev/null
# What is left behind can be a link. Do not write to the file that it points to.
echo 'another module' > "${tmpdir}/linked_module"
ln -sf "${tmpdir}/linked_module" "${archived_module}"
# shellcheck disable=SC2016
create_failing_command mv "*\\ ${replaced_module}" 'kill -KILL $PPID; exit 1'
if PATH="${tmpdir}:${PATH}" dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null 2>&1; then
    echo >&2 'Error: the uninstallation was not interrupted'
    exit 1
fi
rm "${tmpdir}/mv"
if [[ $(readlink "${replaced_module}".dkms-new-*) != "${tmpdir}/linked_module" ]]; then
    echo >&2 "Error: ${replaced_module}.dkms-new is not the link"
    exit 1
fi
dkms install --force -k "${KERNEL_VER}" -m dkms_test -v 1.0 > /dev/null
if [[ $(cat "${archived_module}") != 'another module' || $(sha256sum < "${replaced_module}") != "${original_sum}" ]]; then
    echo >&2 "Error: ${tmpdir}/linked_module was overwritten or ${replaced_module} was not installed"
    exit 1
fi
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
rm -rf /var/lib/dkms/dkms_replace_test/original_module /var/lib/dkms/dkms_test/original_module
dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null

echo 'Failing to restore the original module'
create_failing_command mv "*\\ ${replaced_module}"
PATH="${tmpdir}:${PATH}" run_with_expected_error 6 dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting ${replaced_module}
Restoring archived original module ${replaced_module}
mv: simulated error
Warning: The original module is still in ${archived_module}
Running depmod... done.

Error! Failed to uninstall dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}).
Fix the cause shown above, then try again.
EOF
rm "${tmpdir}/mv"
# There is always one
cmp "${built_module}" "${replaced_module}"
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Finishing an uninstall that was interrupted.
Restoring archived original module ${replaced_module}
Running depmod... done.
Module dkms_replace_test/2.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Interrupting the uninstallation, and running any other command then'
# The result is the same as after a complete uninstallation
interrupt_uninstalling() {
    dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
    # shellcheck disable=SC2016
    create_failing_command rm "*${active_link}*" "$(command -v rm)"' "$@"; kill -KILL $PPID; exit 1'
    if PATH="${tmpdir}:${PATH}" dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null 2>&1; then
        echo >&2 'Error: the uninstallation was not interrupted'
        exit 1
    fi
    rm "${tmpdir}/rm"
    cmp "${built_module}" "${replaced_module}"
}
finished="Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Finishing an uninstall that was interrupted.
Restoring archived original module ${replaced_module}
Running depmod... done."
interrupt_uninstalling
run_status_with_expected_output 'dkms_replace_test' << EOF
dkms_replace_test/2.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built (Original modules exist)
EOF
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
${finished}
Found pre-existing ${replaced_module}, archiving for uninstallation
Installing ${replaced_module}
Running depmod... done.
EOF
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
interrupt_uninstalling
run_with_expected_output dkms unbuild -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
${finished}
Module dkms_replace_test/2.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
EOF
dkms build -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
# Also another version. This one has the same modules.
cp -R /usr/src/dkms_replace_test-2.0 /usr/src/dkms_replace_test-3.0
sed -i 's/"2.0"/"3.0"/' /usr/src/dkms_replace_test-3.0/{dkms.conf,dkms_test.c}
dkms build -k "${KERNEL_VER}" -m dkms_replace_test -v 3.0 > /dev/null 2>&1
interrupt_uninstalling
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 3.0 << EOF
${finished}
Found pre-existing ${replaced_module}, archiving for uninstallation
Installing ${replaced_module}
Running depmod... done.
EOF
dkms remove -k "${KERNEL_VER}" -m dkms_replace_test -v 3.0 > /dev/null
interrupt_uninstalling
dkms add -m dkms_replace_test -v 3.0 > /dev/null
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 3.0 << EOF
${finished}
Module dkms_replace_test/3.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
EOF

echo 'Running a command that quits early after an interruption'
# It has to finish that first, whatever the reason is that it has nothing to do
run_after_interruption() {
    # $1: expected exit status
    # $2...: command
    local interrupt
    local status
    for interrupt in interrupt_replace_test interrupt_uninstalling; do
        "${interrupt}"
        status=0
        "${@:2}" > "${tmpdir}/output" 2>&1 || status=$?
        if [[ ${status} != "$1" || $(sha256sum < "${replaced_module}") != "${original_sum}" ||
              -e ${archived_module%/*} ||
              -e /var/lib/dkms/depmod-pending-${KERNEL_VER}-${KERNEL_ARCH} ]]; then
            echo >&2 "Error: ${interrupt} was not undone by '${*:2}' (status ${status})"
            cat >&2 "${tmpdir}/output"
            exit 1
        fi
    done
    rm "${tmpdir}/output"
}
conf_3=/usr/src/dkms_replace_test-3.0/dkms.conf
cp "${conf_3}" "${tmpdir}/dkms.conf"
echo 'BUILD_EXCLUSIVE_KERNEL="^none$"' >> "${conf_3}"
run_after_interruption 77 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 3.0
# 77 is not an error if it has several kernels to do, so it must not hide this one
interrupt_replace_test
create_failing_command depmod '*'
PATH="${tmpdir}:${PATH}" run_with_expected_error 1 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 3.0 << EOF
Undoing an install of dkms_replace_test for kernel ${KERNEL_VER} (${KERNEL_ARCH}) that was interrupted.
Restoring archived original module ${replaced_module}
Running depmod...(bad exit status: 1)
Failed command:
do_depmod ${KERNEL_VER}
Warning: The /var/lib/dkms/dkms_replace_test/3.0/${KERNEL_VER}/${KERNEL_ARCH}/dkms.conf
for module dkms_replace_test/3.0 includes BUILD_EXCLUSIVE directives
which do not match this kernel/arch/config for any modules.
This indicates that it should not be built.
EOF
rm "${tmpdir}/depmod"
run_after_interruption 0 dkms autoinstall -k "${KERNEL_VER}"
{ cat "${tmpdir}/dkms.conf"; echo 'MAKE="false"'; } > "${conf_3}"
run_after_interruption 10 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 3.0
run_after_interruption 11 dkms autoinstall -k "${KERNEL_VER}"
{ cat "${tmpdir}/dkms.conf"; echo 'AUTOINSTALL=""'; } > "${conf_3}"
run_after_interruption 0 dkms autoinstall -k "${KERNEL_VER}"
cp "${tmpdir}/dkms.conf" "${conf_3}"
touch /etc/dkms/no-autoinstall
run_after_interruption 0 dkms autoinstall -k "${KERNEL_VER}"
rm /etc/dkms/no-autoinstall
run_after_interruption 0 dkms match --templatekernel=fake_kernel -k "${KERNEL_VER}"
run_after_interruption 3 dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 4.0
mv /usr/src/dkms_replace_test-3.0 "${tmpdir}/"
run_after_interruption 4 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 3.0
mv "${tmpdir}/dkms_replace_test-3.0" /usr/src/
rm "${tmpdir}/dkms.conf"

# dkms only finds out which module this is when it adds it
dkms remove -m dkms_replace_test -v 3.0 --all > /dev/null
echo 'BUILD_EXCLUSIVE_KERNEL="^none$"' >> "${conf_3}"
interrupt_replace_test
run_with_expected_error 77 dkms install -k "${KERNEL_VER}" /usr/src/dkms_replace_test-3.0 << EOF
Undoing an install of dkms_replace_test for kernel ${KERNEL_VER} (${KERNEL_ARCH}) that was interrupted.
Restoring archived original module ${replaced_module}
Running depmod... done.
Creating symlink /var/lib/dkms/dkms_replace_test/3.0/source -> /usr/src/dkms_replace_test-3.0

Warning: The /var/lib/dkms/dkms_replace_test/3.0/${KERNEL_VER}/${KERNEL_ARCH}/dkms.conf
for module dkms_replace_test/3.0 includes BUILD_EXCLUSIVE directives
which do not match this kernel/arch/config for any modules.
This indicates that it should not be built.
EOF
run_after_interruption 3 dkms install -k "${KERNEL_VER}" /usr/src/dkms_replace_test-3.0
dkms mktarball -m dkms_replace_test -v 3.0 --source-only --archive "${tmpdir}/3.0.tar.gz" > /dev/null
run_after_interruption 8 dkms install -k "${KERNEL_VER}" "${tmpdir}/3.0.tar.gz"
rm "${tmpdir}/3.0.tar.gz"
# If it can't find out, nothing must have changed. So depmod must not run either.
interrupt_replace_test
if dkms install -k "${KERNEL_VER}" /usr/src/no_such_directory > /dev/null 2>&1 ||
   [[ ! -e /var/lib/dkms/depmod-pending-${KERNEL_VER}-${KERNEL_ARCH} ]]; then
    echo >&2 'Error: dkms install has worked for a directory that does not exist, or has run depmod'
    exit 1
fi
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null

echo 'Running another command while it gets installed or uninstalled'
# dkms can only wait for another one if /proc shows which process has the lock
if [[ -e /proc/self/fdinfo ]]; then
# This is not an interruption, so the other one has to wait. It is started before, as
# it would be taken for a part of that command otherwise, like in a script of a package.
run_with_another_command() {
    # $1: command that dkms runs when the other one starts
    # $2: pattern of its arguments
    # $3: other command
    # $4...: command
    local other_pid
    local status=0
    (
        until [[ -e ${tmpdir}/started ]]; do sleep 0.1; done
        other_status=0
        $3 -k "${KERNEL_VER}" > "${tmpdir}/output_other" 2>&1 || other_status=$?
        echo "status ${other_status}" >> "${tmpdir}/output_other"
    ) &
    other_pid=$!
    cat > "${tmpdir}/$1" << EOF
#!/bin/sh
case "\$*" in
    $2)
        touch "${tmpdir}/started"
        until grep -qs -e '^Waiting for' -e '^status' "${tmpdir}/output_other"; do sleep 0.1; done
        ;;
esac
exec "$(command -v "$1")" "\$@"
EOF
    chmod +x "${tmpdir}/$1"
    PATH="${tmpdir}:${PATH}" "${@:4}" > "${tmpdir}/output" 2>&1 || status=$?
    touch "${tmpdir}/started"
    wait "${other_pid}"
    if [[ ${status} != 0 || $(head -n 1 "${tmpdir}/output_other") != "Waiting for another dkms process." ||
          $(tail -n 1 "${tmpdir}/output_other") != "status 0" ]]; then
        echo >&2 "Error: '${*:4}' failed (status ${status}), or '$3' did not wait for it"
        cat >&2 "${tmpdir}/output" "${tmpdir}/output_other"
        exit 1
    fi
    rm "${tmpdir}/$1" "${tmpdir}/started" "${tmpdir}/output" "${tmpdir}/output_other"
}
for other_command in 'dkms autoinstall' 'dkms match --templatekernel=fake_kernel'; do
    touch /etc/dkms/no-autoinstall
    run_with_another_command mv "*\\ ${replaced_module}" "${other_command}" \
        dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0
    rm /etc/dkms/no-autoinstall
    cmp "${built_module}" "${replaced_module}"
    run_with_another_command rm "*/kernel-${KERNEL_VER}-${KERNEL_ARCH}" \
        'dkms install -m dkms_replace_test -v 2.0' \
        dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0
    cmp "${built_module}" "${replaced_module}"
    dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
    if [[ $(sha256sum < "${replaced_module}") != "${original_sum}" || -e ${archived_module%/*} ]]; then
        echo >&2 "Error: ${replaced_module} was not restored"
        exit 1
    fi
done

# The other one must not wait only while this one changes the modules. What this one
# has found out before also has to stay true, like which version is installed.
sed -i '/^BUILD_EXCLUSIVE_KERNEL=/d' "${conf_3}"
run_with_another_command modinfo '*' 'dkms install -m dkms_replace_test -v 3.0' \
    dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0
cmp "${built_module/2.0/3.0}" "${replaced_module}"
dkms unbuild -k "${KERNEL_VER}" -m dkms_replace_test -v 3.0 > /dev/null
echo 'BUILD_EXCLUSIVE_KERNEL="^none$"' >> "${conf_3}"
run_with_another_command rm "*/2.0/${KERNEL_VER}/${KERNEL_ARCH}" 'dkms install -m dkms_replace_test -v 2.0' \
    dkms unbuild -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0
cmp "${built_module}" "${replaced_module}"
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
# Only the one that has created this file can delete it
run_with_another_command rm '*/depmod-pending-*' 'dkms uninstall -m dkms_replace_test -v 2.0' \
    dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0
if [[ $(sha256sum < "${replaced_module}") != "${original_sum}" || -e ${archived_module%/*} ]]; then
    echo >&2 "Error: ${replaced_module} was not restored"
    exit 1
fi
fi

# Not every user can keep dkms waiting
if [[ $(stat -c %a /run/dkms.lock) != 600 ]]; then
    echo >&2 'Error: other users can open /run/dkms.lock'
    exit 1
fi

# Without the lock, it must not go on
# shellcheck disable=SC2016
for flock_error in 'exit 2' 'kill -KILL $$'; do
    printf '#!/bin/sh\n%s\n' "${flock_error}" > "${tmpdir}/flock"
    chmod +x "${tmpdir}/flock"
    if PATH="${tmpdir}:${PATH}" timeout 60 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > "${tmpdir}/output" 2>&1 ||
       ! grep -q '^Error! Cannot lock' "${tmpdir}/output" || [[ -e ${active_link} ]]; then
        echo >&2 "Error: it does not notice if flock fails (${flock_error})"
        cat >&2 "${tmpdir}/output"
        exit 1
    fi
done
rm "${tmpdir}/flock" "${tmpdir}/output"

# If it gets killed, the command that it was running keeps the lock until it is done
cat > "${tmpdir}/depmod" << EOF
#!/bin/sh
dkms_pid=\$(cat /run/dkms.lock)
kill "\${dkms_pid}"
while kill -0 "\${dkms_pid}" 2> /dev/null; do sleep 0.1; done
status=0
flock -n /run/dkms.lock true || status=\$?
echo "status \${status}" > "${tmpdir}/output"
EOF
chmod +x "${tmpdir}/depmod"
(PATH="${tmpdir}:${PATH}" dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null 2>&1) || true
until grep -qs '^status' "${tmpdir}/output"; do sleep 0.1; done
if [[ $(cat "${tmpdir}/output") != "status 1" ]]; then
    echo >&2 "Error: the lock was gone while depmod was still running"
    exit 1
fi
rm "${tmpdir}/depmod" "${tmpdir}/output"
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null

if [[ -e /proc/self/fdinfo ]]; then
# If a script of the package runs dkms, that must not wait. And if it leaves a process
# behind, the next command must not wait for that.
cat > /usr/src/dkms_replace_test-2.0/run_dkms.sh << EOF
#!/bin/sh
sleep 300 > /dev/null 2>&1 &
echo "\$!" > "${tmpdir}/sleep_pid"
exec timeout 60 dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0
EOF
chmod +x /usr/src/dkms_replace_test-2.0/run_dkms.sh
echo 'POST_INSTALL="run_dkms.sh"' >> /usr/src/dkms_replace_test-2.0/dkms.conf
dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
sed -i '/^POST_INSTALL=/d' /usr/src/dkms_replace_test-2.0/dkms.conf
if ! timeout 60 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null; then
    echo >&2 'Error: dkms has waited for a process that a script has left behind'
    exit 1
fi
kill "$(cat "${tmpdir}/sleep_pid")"
rm "${tmpdir}/sleep_pid"
cmp "${built_module}" "${replaced_module}"
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null

# It must not wait either if the dkms that has started the script got killed, as the
# script itself keeps the lock then
cat > /usr/src/dkms_replace_test-2.0/run_dkms.sh << EOF
#!/bin/sh
kill -KILL "\$(cat /run/dkms.lock)"
timeout 60 dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > "${tmpdir}/output" 2>&1
echo "status \$?" >> "${tmpdir}/output"
EOF
echo 'POST_INSTALL="run_dkms.sh"' >> /usr/src/dkms_replace_test-2.0/dkms.conf
(dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null 2>&1) || true
until grep -qs '^status' "${tmpdir}/output"; do sleep 0.1; done
if [[ $(tail -n 1 "${tmpdir}/output") != "status 0" ]] || grep '^Waiting' "${tmpdir}/output"; then
    echo >&2 'Error: dkms has waited for the script that is running it'
    cat >&2 "${tmpdir}/output"
    exit 1
fi
rm "${tmpdir}/output"
sed -i '/^POST_INSTALL=/d' /usr/src/dkms_replace_test-2.0/dkms.conf

# The same if the script replaces itself with dkms: that one has the lock itself then. If
# it is not dkms that has locked the file, there can be anything in it.
for content in "" self; do
    # shellcheck disable=SC2016
    if ! timeout 60 sh -c 'exec 9> /run/dkms.lock; flock 9; echo "$2" >&9; exec dkms install -k "$1" -m dkms_replace_test -v 2.0' \
         sh "${KERNEL_VER}" "${content}" > "${tmpdir}/output" 2>&1 || grep '^Waiting' "${tmpdir}/output"; then
        echo >&2 "Error: dkms has waited for itself (${content})"
        cat >&2 "${tmpdir}/output"
        exit 1
    fi
    rm "${tmpdir}/output"
done
fi

# If it cannot find that out, it must not wait forever
create_failing_command grep '*FLOCK*'
PATH="${tmpdir}:${PATH}" run_with_expected_error 1 timeout 60 flock /run/dkms.lock \
    dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF

Error! Another dkms process is running.
Cannot find out if it waits for this one, as /proc does not show who has a lock.
EOF
rm "${tmpdir}/grep"

if [[ -e /proc/self/fdinfo ]]; then
# But not if just its number is still in the file, from an earlier process. This can also
# be the number of a parent that has the file open, but not the lock.
# shellcheck disable=SC2016
for script in 'echo "$$" > /run/dkms.lock; exec dkms uninstall -k "$1" -m dkms_replace_test -v 2.0' \
              'echo "$$" > /run/dkms.lock; exec 9< /run/dkms.lock; dkms uninstall -k "$1" -m dkms_replace_test -v 2.0; exit $?'; do
    dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
    flock /run/dkms.lock sh -c 'touch "$1/started"; until grep -qs -e "^Waiting" -e "^status" "$1/output"; do sleep 0.1; done' \
        sh "${tmpdir}" &
    until [[ -e ${tmpdir}/started ]]; do sleep 0.1; done
    timeout 60 sh -c "${script}" sh "${KERNEL_VER}" > "${tmpdir}/output" 2>&1 || true
    echo 'status' >> "${tmpdir}/output"
    if [[ $(head -n 1 "${tmpdir}/output") != "Waiting for another dkms process." || -e ${active_link} ]]; then
        echo >&2 "Error: dkms did not wait, although another process has the lock (${script})"
        cat >&2 "${tmpdir}/output"
        exit 1
    fi
    rm "${tmpdir}/started" "${tmpdir}/output"
done

# But if the script has left it behind, nobody waits for it, so it has to wait
cat > /usr/src/dkms_replace_test-2.0/run_dkms.sh << EOF
#!/bin/sh
(
    while kill -0 "\$\$" 2> /dev/null; do sleep 0.1; done
    timeout 60 dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0
    printf '\nstatus %s\n' "\$?"
) > "${tmpdir}/output" 2>&1 &
EOF
echo 'POST_INSTALL="run_dkms.sh"' >> /usr/src/dkms_replace_test-2.0/dkms.conf
cat > "${tmpdir}/depmod" << EOF
#!/bin/sh
until grep -q -e '^Waiting' -e '^status' "${tmpdir}/output"; do sleep 0.1; done
exec "$(command -v depmod)" "\$@"
EOF
chmod +x "${tmpdir}/depmod"
PATH="${tmpdir}:${PATH}" dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
until grep -q '^status' "${tmpdir}/output"; do sleep 0.1; done
if [[ $(head -n 1 "${tmpdir}/output") != "Waiting for another dkms process." ||
      $(tail -n 1 "${tmpdir}/output") != "status 0" ]]; then
    echo >&2 'Error: a dkms that a script has left behind did not wait'
    cat >&2 "${tmpdir}/output"
    exit 1
fi
rm "${tmpdir}/depmod" "${tmpdir}/output"
sed -i '/^POST_INSTALL=/d' /usr/src/dkms_replace_test-2.0/dkms.conf

# The scripts in an RPM run dkms, too. This one gives the lock away for them, so they
# have to wait if somebody else has got it.
cat > "${tmpdir}/rpm" << EOF
#!/bin/sh
[ "\$1" = -Uvh ] || exit 1
flock /run/dkms.lock sh -c 'touch "${tmpdir}/started"; until grep -qs -e "^Waiting" -e "^status" "${tmpdir}/output"; do sleep 0.1; done' &
until [ -e "${tmpdir}/started" ]; do sleep 0.1; done
timeout 60 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > "${tmpdir}/output" 2>&1
echo "status \$?" >> "${tmpdir}/output"
EOF
chmod +x "${tmpdir}/rpm"
touch "${tmpdir}/test.rpm"
PATH="${tmpdir}:${PATH}" dkms ldtarball "${tmpdir}/test.rpm" -k "${KERNEL_VER}" > /dev/null
if [[ $(head -n 1 "${tmpdir}/output") != "Waiting for another dkms process." ||
      $(tail -n 1 "${tmpdir}/output") != "status 0" ]]; then
    echo >&2 'Error: dkms did not wait while rpm was running it'
    cat >&2 "${tmpdir}/output"
    exit 1
fi
rm "${tmpdir}/rpm" "${tmpdir}/test.rpm" "${tmpdir}/started" "${tmpdir}/output"
cmp "${built_module}" "${replaced_module}"

# What it installs that way must not get mixed up with another version
cat > /usr/src/dkms_replace_test-2.0/run_dkms.sh << EOF
#!/bin/sh
exec timeout 60 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0
EOF
echo 'POST_REMOVE="run_dkms.sh"' >> /usr/src/dkms_replace_test-2.0/dkms.conf
sed -i '/^BUILD_EXCLUSIVE_KERNEL=/d' "${conf_3}"
if dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 3.0 > "${tmpdir}/output" 2>&1 ||
   ! grep -q '^Error! Another dkms command has changed dkms_replace_test in the meantime' "${tmpdir}/output"; then
    echo >&2 'Error: two versions got installed at the same time'
    cat >&2 "${tmpdir}/output"
    exit 1
fi
rm "${tmpdir}/output"
cmp "${built_module}" "${replaced_module}"
dkms unbuild -k "${KERNEL_VER}" -m dkms_replace_test -v 3.0 > /dev/null
echo 'BUILD_EXCLUSIVE_KERNEL="^none$"' >> "${conf_3}"
sed -i '/^POST_REMOVE=/d' /usr/src/dkms_replace_test-2.0/dkms.conf
rm /usr/src/dkms_replace_test-2.0/run_dkms.sh
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
if [[ $(sha256sum < "${replaced_module}") != "${original_sum}" || -e ${archived_module%/*} ]]; then
    echo >&2 "Error: ${replaced_module} was not restored"
    exit 1
fi
fi

# A script of the package can also get interrupted. The next command has to undo that, so this
# one must not start over.
cat > /usr/src/dkms_replace_test-2.0/interrupted.sh << EOF
#!/bin/sh
mkdir -p "${archived_module%/*}"
echo "older ${replaced_module}" > "${archived_module%/*}/.installing"
EOF
chmod +x /usr/src/dkms_replace_test-2.0/interrupted.sh
echo 'PRE_INSTALL="interrupted.sh"' >> /usr/src/dkms_replace_test-2.0/dkms.conf
run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Running the pre_install script:

Error! Another dkms command has changed dkms_replace_test in the meantime. Try again.
EOF
sed -i '/^PRE_INSTALL=/d' /usr/src/dkms_replace_test-2.0/dkms.conf
rm /usr/src/dkms_replace_test-2.0/interrupted.sh
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
if [[ $(sha256sum < "${replaced_module}") != "${original_sum}" || -e ${archived_module%/*} ]]; then
    echo >&2 "Error: ${replaced_module} was not restored"
    exit 1
fi

echo 'Failing to undo an interrupted installation when all modules get installed'
interrupt_replace_test
create_failing_command mv "*\\ ${replaced_module}"
PATH="${tmpdir}:${PATH}" run_with_expected_error 6 dkms match --templatekernel=fake_kernel -k "${KERNEL_VER}" << EOF
Undoing an install of dkms_replace_test for kernel ${KERNEL_VER} (${KERNEL_ARCH}) that was interrupted.
Restoring archived original module ${replaced_module}
mv: simulated error
Warning: The original module is still in ${archived_module}
Running depmod... done.

Error! Cannot undo a previous install that is incomplete.
Fix the cause shown above, then try again.
EOF
PATH="${tmpdir}:${PATH}" run_with_expected_error 11 dkms autoinstall -k "${KERNEL_VER}" << EOF
Undoing an install of dkms_replace_test for kernel ${KERNEL_VER} (${KERNEL_ARCH}) that was interrupted.
Restoring archived original module ${replaced_module}
mv: simulated error
Warning: The original module is still in ${archived_module}

Error! Cannot undo a previous install that is incomplete.
Fix the cause shown above, then try again.
Running depmod... done.
Autoinstall on ${KERNEL_VER} succeeded for module(s) dkms_test.
Autoinstall on ${KERNEL_VER} failed for module(s) dkms_replace_test(6).

Error! One or more modules failed to install during autoinstall.
Refer to previous errors for more information.
EOF
# If it doesn't know before which module this is, it must not add or replace anything
dkms mktarball -m dkms_replace_test -v 3.0 --source-only --archive "${tmpdir}/source.tar.gz" > /dev/null
dkms mktarball -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 --binaries-only --archive "${tmpdir}/binaries.tar.gz" > /dev/null
dkms remove -m dkms_replace_test -v 3.0 --all > /dev/null
cp -R /usr/src/dkms_replace_test-3.0 "${tmpdir}/source"
touch /usr/src/dkms_replace_test-3.0/still_there "${built_module%/module/*}/still_there"
for source in source source.tar.gz binaries.tar.gz; do
    status=0
    PATH="${tmpdir}:${PATH}" dkms install --force -k "${KERNEL_VER}" "${tmpdir}/${source}" > "${tmpdir}/output" 2>&1 || status=$?
    if [[ ${status} != 6 || -e /var/lib/dkms/dkms_replace_test/3.0 ||
          ! -e /usr/src/dkms_replace_test-3.0/still_there || ! -e ${built_module%/module/*}/still_there ]]; then
        echo >&2 "Error: ${source} was added after an error (status ${status})"
        cat >&2 "${tmpdir}/output"
        exit 1
    fi
done
rm -r "${tmpdir}/mv" "${tmpdir}/output" "${tmpdir}/source" "${tmpdir}/source.tar.gz" "${tmpdir}/binaries.tar.gz" \
    "${built_module%/module/*}/still_there" /usr/src/dkms_replace_test-3.0
interrupt_uninstalling
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
${finished}
Module dkms_replace_test/2.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
EOF
if [[ $(sha256sum < "${replaced_module}") != "${original_sum}" || -e ${archived_module%/*} ]]; then
    echo >&2 "Error: ${replaced_module} was not restored"
    exit 1
fi
# If only the empty directories were not deleted, there is nothing to finish
mkdir -p "${archived_module%/*}/collisions${replaced_module%/*}"
dkms match --templatekernel=fake_kernel -k "${KERNEL_VER}" > /dev/null
if [[ -e /var/lib/dkms/dkms_replace_test/original_module ]]; then
    echo >&2 'Error: the empty directories were not deleted'
    exit 1
fi
mkdir -p "${archived_module%/*}"
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Found pre-existing ${replaced_module}, archiving for uninstallation
Installing ${replaced_module}
Running depmod... done.
EOF
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null

echo 'Keeping the archived module if something overwrites the other one meanwhile'
# It may not be a link to the module that is still in place
interrupt_replacing cp "*\\ ${replaced_module}.dkms-new-*"
cp -p "${archived_module}" "${tmpdir}/original_module"
echo 'another module' > "${replaced_module}"
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Undoing an install of dkms_replace_test for kernel ${KERNEL_VER} (${KERNEL_ARCH}) that was interrupted.
Warning: Not restoring ${replaced_module}, as there is a different one now.
The archived original module is left in ${archived_module}.old
Running depmod... done.
Module dkms_replace_test/2.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
EOF
cmp "${tmpdir}/original_module" "${archived_module}.old"
mv "${tmpdir}/original_module" "${replaced_module}"
rm -r "${archived_module%/*}"

echo 'Restoring a link that has replaced the original module'
# It is relative, so it is broken while it is archived
mv "${replaced_module}" "${replaced_module%/*}/original_module"
ln -s original_module "${replaced_module}"
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Found pre-existing ${replaced_module}, archiving for uninstallation
Installing ${replaced_module}
Running depmod... done.
EOF
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting ${replaced_module}
Restoring archived original module ${replaced_module}
Running depmod... done.
EOF
if [[ $(readlink "${replaced_module}") != original_module || -e ${archived_module%/*} ]]; then
    echo >&2 "Error: ${replaced_module} was not restored"
    exit 1
fi
dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
# It is there already if this got interrupted
ln -sf original_module "${replaced_module}"
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
if [[ -e ${archived_module%/*} ]]; then
    echo >&2 "Error: ${archived_module} was kept, but it is the same"
    exit 1
fi

echo 'Keeping a link that was created in the place of the original one'
other_module="${built_module%/*}/another_module"
echo 'another module' > "${other_module}"
for old in "${archived_module}.old" "${archived_module}.old.old"; do
    dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
    ln -sf "${other_module}" "${replaced_module}"
    run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Keeping ${replaced_module}, as it cannot be identified as ours.
Warning: Not restoring ${replaced_module}, as there is a different one now.
The archived original module is left in ${old}
Running depmod... done.
EOF
    if [[ $(readlink "${replaced_module}") != "${other_module}" || $(readlink "${archived_module}.old") != original_module ]]; then
        echo >&2 "Error: ${replaced_module} or ${archived_module}.old was overwritten"
        exit 1
    fi
    ln -sf original_module "${replaced_module}"
done
# Keep broken links, including one to another version.
rm "${other_module}"
for other_module in "${other_module}" "${built_module/2.0/1.0}"; do
    rm -r "${archived_module%/*}"
    dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
    ln -sf "${other_module}" "${replaced_module}"
    dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
    if [[ $(readlink "${replaced_module}") = "${other_module}" ]]; then
        mv "${archived_module}.old" "${replaced_module}"
    fi
    if [[ $(readlink "${replaced_module}") != original_module ]]; then
        echo >&2 "Error: ${replaced_module} was overwritten or not restored (${other_module})"
        exit 1
    fi
done
mv "${replaced_module%/*}/original_module" "${replaced_module}"

echo 'Replacing it if there is a link with the same name in another directory'
other_link="/lib/modules/${KERNEL_VER}/extra/${replaced_module##*/}"
[[ ${expected_dest_loc} != extra ]] || other_link="/lib/modules/${KERNEL_VER}/updates/${replaced_module##*/}"
mkdir -p "${other_link%/*}"
# If there is a module in /extra, dkms does not look for a link in /updates
if [[ ${expected_dest_loc} != extra ]]; then
    ln -s "${built_module}" "${other_link}"
    create_failing_command rm "*\\ ${other_link}"
    PATH="${tmpdir}:${PATH}" run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Found pre-existing ${other_link}, archiving for uninstallation
Found pre-existing ${replaced_module}, archiving for uninstallation
Installing ${replaced_module}
rm: simulated error
Restoring archived original module ${replaced_module}
Running depmod... done.

Error! Deleting '${other_link}' failed
EOF
    rm "${tmpdir}/rm"
    rm "${other_link}"
    # The second one points to the place of the new module
    for other_module in "${built_module}" "${replaced_module}"; do
        ln -s "${other_module}" "${other_link}"
        run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Found pre-existing ${other_link}, archiving for uninstallation
Found pre-existing ${replaced_module}, archiving for uninstallation
Installing ${replaced_module}
Running depmod... done.
EOF
        if [[ -L ${other_link} ]]; then
            echo >&2 "Error: ${other_link} was not archived"
            exit 1
        fi
        dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
        if [[ $(readlink "${other_link}") != "${other_module}" || $(sha256sum < "${replaced_module}") != "${original_sum}" ]]; then
            echo >&2 "Error: ${other_link} or ${replaced_module} was not restored"
            exit 1
        fi
        rm "${other_link}"
    done
fi
ln -f "${replaced_module}" "${other_link}"
dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
if [[ $(find "${archived_module%/*}" -name "${replaced_module##*/}" | wc -l) != 2 ]]; then
    echo >&2 'Error: not every original module was archived once'
    exit 1
fi
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
rm "${other_link}"
rmdir -p --ignore-fail-on-non-empty "${other_link%/*}"

echo 'Replacing it if there is a link next to it with a different compression suffix'
other_link="${replaced_module%.ko*}.ko"
[[ ${mod_compression_ext} ]] || other_link+=".xz"
# The second one could be from symlink_modules, but dkms would not install it
# with that name
for other_module in "${tmpdir}/dkms_test.ko" "${built_module/2.0/1.0}"; do
    mkdir -p "${other_module%/*}"
    cp "${replaced_module}" "${other_module}"
    ln -s "${other_module}" "${other_link}"
    dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
    dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
    if [[ $(readlink "${other_link}") != "${other_module}" || $(sha256sum < "${replaced_module}") != "${original_sum}" ]]; then
        echo >&2 "Error: ${other_link} or ${replaced_module} was not restored"
        exit 1
    fi
    rm "${other_link}"
done
rm -r /var/lib/dkms/dkms_replace_test/1.0

echo 'Replacing a broken link'
# If it leads to another module or kernel in the DKMS tree, dkms has not installed it
for link_target in "${built_module%/*}/another_module" "${built_module/${KERNEL_VER}/${KERNEL_VER}-other}" missing; do
    ln -sf "${link_target}" "${replaced_module}"
    run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Found pre-existing ${replaced_module}, archiving for uninstallation
Installing ${replaced_module}
Running depmod... done.
EOF
    dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
    if [[ $(readlink "${replaced_module}") != "${link_target}" ]]; then
        echo >&2 "Error: ${replaced_module} was not restored"
        exit 1
    fi
done

echo 'Replacing it and a module in another directory'
other_module="/lib/modules/${KERNEL_VER}/extra/${replaced_module##*/}"
[[ ${expected_dest_loc} != extra ]] || other_module="/lib/modules/${KERNEL_VER}/updates/${replaced_module##*/}"
# No matter which one is found first, the broken link must not replace ours before
# the other one is back. There would not be any module.
for order in "sort" "sort -r"; do
    mkdir -p "${other_module%/*}"
    cp "${tmpdir}/dkms_test.ko" "${other_module}"
    dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
    create_failing_command find '*-name\ *.origin' "$(command -v find) \"\$@\" | ${order}; exit"
    create_failing_command mv "*\\ ${other_module}"
    if PATH="${tmpdir}:${PATH}" dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null 2>&1; then
        echo >&2 'Error: the uninstallation did not fail'
        exit 1
    fi
    cmp "${built_module}" "${replaced_module}"
    rm "${tmpdir}/find" "${tmpdir}/mv"
    dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
    if [[ $(readlink "${replaced_module}") != missing ]] || ! cmp "${tmpdir}/dkms_test.ko" "${other_module}"; then
        echo >&2 "Error: ${replaced_module} or ${other_module} was not restored"
        exit 1
    fi
    rm "${other_module}"
done
# A file with the old temporary name can belong to somebody else.
mkdir -p "${other_module%/*}"
cp "${tmpdir}/dkms_test.ko" "${other_module}"
dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
mkdir -p "${other_module%/*}"
cp "${tmpdir}/dkms_test.ko" "${other_module}"
echo incomplete > "${other_module}.dkms-new"
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
if [[ ! -e ${other_module} || $(cat "${other_module}.dkms-new") != incomplete ]]; then
    echo >&2 "Error: ${other_module} was deleted, or ${other_module}.dkms-new was changed"
    exit 1
fi
rm "${other_module}.dkms-new"
# A link that is there instead is not from dkms, no matter where it leads
dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
mkdir -p "${other_module%/*}"
ln -s "${built_module/2.0/1.0}" "${other_module}"
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
if [[ $(readlink "${other_module}") != "${built_module/2.0/1.0}" ]]; then
    echo >&2 "Error: ${other_module} was overwritten"
    exit 1
fi
cmp "${tmpdir}/dkms_test.ko" "$(find "${archived_module%/*}" -name '*.old')"
rm -r "${archived_module%/*}"
rm "${other_module}"
rmdir -p --ignore-fail-on-non-empty "${other_module%/*}"
mv "${tmpdir}/dkms_test.ko" "${replaced_module}"

echo 'Keeping a module that was installed in the place of the original one'
dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
echo 'another module' > "${replaced_module}"
# Put another file next to the replacement.
echo incomplete > "${replaced_module}.dkms-new"
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Keeping ${replaced_module}, as it cannot be identified as ours.
Warning: Not restoring ${replaced_module}, as there is a different one now.
The archived original module is left in ${archived_module}.old
Running depmod... done.
EOF
if [[ $(cat "${replaced_module}") != 'another module' ]]; then
    echo >&2 "Error: ${replaced_module} was overwritten"
    exit 1
fi
if [[ $(cat "${replaced_module}.dkms-new") != incomplete ]]; then
    echo >&2 "Error: ${replaced_module}.dkms-new was changed"
    exit 1
fi
rm "${replaced_module}.dkms-new"

echo 'Keeping a link that was created in the place of the installed module'
# It does not matter what it leads to, that can be deleted at any time. Not even if it is
# our module, as dkms has copied that.
mv "${archived_module}.old" "${tmpdir}/old_module"
for state in missing empty original copy built hard_link link; do
    echo 'original module' > "${replaced_module}"
    dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
    link_target="${built_module%/*}/another_module"
    case ${state} in
        empty) : > "${link_target}" ;;
        original) echo 'original module' > "${link_target}" ;;
        copy) cp "${built_module}" "${link_target}" ;;
        built) link_target="${built_module}" ;;
        hard_link) ln "${built_module}" "${link_target}" ;;
        link) ln -s "${built_module}" "${link_target}" ;;
    esac
    touch -r "${replaced_module}" "${tmpdir}/reference"
    ln -sf "${link_target}" "${replaced_module}"
    touch -h -r "${tmpdir}/reference" "${replaced_module}"
    dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
    if [[ $(readlink "${replaced_module}") != "${link_target}" || ! -f ${archived_module}.old ||
          -L ${archived_module}.old || $(cat "${archived_module}.old") != 'original module' ]]; then
        echo >&2 "Error: ${replaced_module} or the original module was lost (${state})"
        exit 1
    fi
    rm -f "${replaced_module}" "${archived_module}.old" "${built_module%/*}/another_module" "${tmpdir}/reference"
done
mkdir -p "${archived_module%/*}"
mv "${tmpdir}/old_module" "${archived_module}.old"

echo 'Failing to read a link of its own when it gets uninstalled'
echo 'symlink_modules="yes"' > /etc/dkms/framework.conf.d/dkms_test_framework.conf
# On Red Hat and SUSE based distributions, weak-modules would get a list of the
# links before that, and complain about a broken one
echo 'NO_WEAK_MODULES="yes"' >> /usr/src/dkms_replace_test-2.0/dkms.conf
for result in stat readlink; do
    dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
    # shellcheck disable=SC2016
    create_failing_command "${result}" "*${replaced_module}" 'rm "$0"; exit 1'
    PATH="${tmpdir}:${PATH}" run_with_expected_error 6 dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
${result}: simulated error

Error! Cannot read ${replaced_module}
EOF
    dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
    if [[ -L ${replaced_module} ]]; then
        echo >&2 "Error: ${replaced_module} was not deleted"
        exit 1
    fi
    mkdir -p "${replaced_module%/*}"
done

echo 'Keeping what has replaced a link of its own'
# Only delete the link that dkms has created, also if it is broken. Older versions did not
# write down which one that was. But they always created it with the same target.
for state in same broken older_same newer_link file older_link older_hard_link; do
    dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
    [[ ${state} != older_* ]] || rm "${built_module%/module/*}/.installed_modules"
    if [[ ${state} = older_same ]]; then
        # If such a version got interrupted, it can have put back the original module,
        # which is another link to the same file
        other_link="/lib/modules/${KERNEL_VER}/another_directory/${replaced_module##*/}"
        mkdir -p "${archived_module%/*}" "${other_link%/*}"
        ln -s "${built_module}" "${other_link}"
        echo "${other_link}" > "${archived_module}.origin"
    fi
    result="Keeping ${replaced_module}, as it cannot be identified as ours."
    case ${state} in
        *same) result="Deleting ${replaced_module}" ;;
        broken)
            result="Deleting ${replaced_module}"
            mv "${built_module}" "${tmpdir}/built_module"
            ;;
        newer_link) ln -sf "${built_module}" "${replaced_module}" ;;
        file)
            rm "${replaced_module}"
            cp "${built_module}" "${replaced_module}"
            ;;
        older_link)
            ln -s "${built_module}" "${tmpdir}/linked_module"
            ln -sf "${tmpdir}/linked_module" "${replaced_module}"
            ;;
        older_hard_link)
            ln "${built_module}" "${built_module%/*}/another_module"
            ln -sf "${built_module%/*}/another_module" "${replaced_module}"
            ;;
    esac
    run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
${result}
Running depmod... done.
EOF
    [[ ${state} != broken ]] || mv "${tmpdir}/built_module" "${built_module}"
    if [[ ${result} = Deleting* && ( -e ${replaced_module} || -L ${replaced_module} ) ]] ||
       [[ ${result} != Deleting* && ! -e ${replaced_module} ]]; then
        echo >&2 "Error: ${replaced_module} was not deleted, or it was, but is not from dkms (${state})"
        exit 1
    fi
    [[ ${state} != older_same ]] || rm "${other_link}"
    rm -f "${replaced_module}" "${tmpdir}/linked_module" "${built_module%/*}/another_module"
    mkdir -p "${replaced_module%/*}"
done
rm /etc/dkms/framework.conf.d/dkms_test_framework.conf
sed -i '/^NO_WEAK_MODULES=/d' /usr/src/dkms_replace_test-2.0/dkms.conf

echo 'Failing to install it where there is a directory'
mkdir "${replaced_module}"
run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF

Error! ${replaced_module} is a directory.
EOF
rmdir "${replaced_module}"

echo 'Uninstalling it when there is a directory in its place'
dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
rm "${replaced_module}"
mkdir "${replaced_module}"
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
rmdir "${replaced_module}"

echo 'Keeping a module that is identical, but was not installed by dkms'
cp "${built_module}" "${replaced_module}"
run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Module ${replaced_module} already installed at version 2.0, override by specifying --force

Error! Installation aborted.
EOF
cmp "${built_module}" "${replaced_module}"

echo 'Keeping it if the pre_install script fails'
printf '#!/bin/sh\nexit 1\n' > /usr/src/dkms_replace_test-2.0/fail.sh
chmod +x /usr/src/dkms_replace_test-2.0/fail.sh
echo 'PRE_INSTALL="fail.sh"' >> /usr/src/dkms_replace_test-2.0/dkms.conf
run_with_expected_error 101 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Running the pre_install script:

Error! pre_install failed, aborting install.
You may override by specifying --force.
EOF
sed -i '/^PRE_INSTALL=/d' /usr/src/dkms_replace_test-2.0/dkms.conf
rm /usr/src/dkms_replace_test-2.0/fail.sh
cmp "${built_module}" "${replaced_module}"

echo 'Undoing an installation after another DKMS package has archived its module and put it back'
rm "${replaced_module}"
interrupt_replace_test
cp -p "${replaced_module}" "${tmpdir}/dkms_test.ko"
mv "${tmpdir}/dkms_test.ko" "${replaced_module}"
create_failing_command rm "*\\ ${replaced_module}"
PATH="${tmpdir}:${PATH}" run_with_expected_error 6 dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Undoing an install of dkms_replace_test for kernel ${KERNEL_VER} (${KERNEL_ARCH}) that was interrupted.
rm: simulated error
Running depmod... done.

Error! Cannot undo a previous install that is incomplete.
Fix the cause shown above, then try again.
EOF
rm "${tmpdir}/rm"
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
if [[ -e ${replaced_module} ]]; then
    echo >&2 "Error: ${replaced_module} was not deleted"
    exit 1
fi
mkdir -p "${replaced_module%/*}"
cp "${built_module}" "${replaced_module}"

echo 'Keeping it if it was installed after an interrupted installation'
rm "${replaced_module}"
interrupt_replace_test
cp -p "${built_module}" "${tmpdir}/dkms_test.ko"
touch -d '1 day ago' "${tmpdir}/dkms_test.ko"
mv "${tmpdir}/dkms_test.ko" "${replaced_module}"
run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Undoing an install of dkms_replace_test for kernel ${KERNEL_VER} (${KERNEL_ARCH}) that was interrupted.
Running depmod... done.
Module ${replaced_module} already installed at version 2.0, override by specifying --force

Error! Installation aborted.
EOF
cmp "${built_module}" "${replaced_module}"

echo 'Keeping a module that was copied over it at the same time'
other_module="/var/lib/dkms/dkms_test/1.0/${KERNEL_VER}/${KERNEL_ARCH}/module/dkms_test.ko${mod_compression_ext}"
rm "${replaced_module}"
interrupt_replace_test
touch -r "${replaced_module}" "${tmpdir}/mtime"
cp "${other_module}" "${replaced_module}"
touch -r "${tmpdir}/mtime" "${replaced_module}"
echo 'another module' > "${archived_module}"
echo "${replaced_module}" > "${archived_module}.origin"
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Undoing an install of dkms_replace_test for kernel ${KERNEL_VER} (${KERNEL_ARCH}) that was interrupted.
Warning: Not restoring ${replaced_module}, as there is a different one now.
The archived original module is left in ${archived_module}.old.old
Running depmod... done.
Found pre-existing ${replaced_module}, archiving for uninstallation
Installing ${replaced_module}
Running depmod... done.
EOF
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
cmp "${other_module}" "${replaced_module}"
if [[ $(cat "${archived_module}.old.old") != 'another module' ]]; then
    echo >&2 "Error: ${archived_module}.old was overwritten"
    exit 1
fi
rm "${archived_module}.old.old"

echo 'Keeping it if another DKMS package has put it back too late for the original one'
interrupt_replace_test
mv "${replaced_module}" "${tmpdir}/dkms_test.ko"
echo 'another module' > "${replaced_module}"
create_failing_command rm "*\\ ${archived_module}.origin"
if PATH="${tmpdir}:${PATH}" dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null 2>&1; then
    echo >&2 'Error: a failing rm was ignored'
    exit 1
fi
rm "${tmpdir}/rm"
mv "${tmpdir}/dkms_test.ko" "${replaced_module}"
dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
cmp "${built_module}" "${replaced_module}"
cmp "${other_module}" "${archived_module}.old.old"
rm "${archived_module}.old.old"

echo 'Keeping it with --force if an older version was interrupted'
mv "${archived_module}.old" "${replaced_module}"
interrupt_replace_test
rm "${archived_module%/*}/.installing"
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 --force << EOF
Running depmod... done.
Undoing an install of dkms_replace_test for kernel ${KERNEL_VER} (${KERNEL_ARCH}) that was interrupted.
Warning: Not restoring ${replaced_module}, as there is a different one now.
The archived original module is left in ${archived_module}.old
Running depmod... done.
Found pre-existing ${replaced_module}, archiving for uninstallation
Installing ${replaced_module}
Running depmod... done.
EOF
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting ${replaced_module}
Restoring archived original module ${replaced_module}
Running depmod... done.
EOF
cmp "${built_module}" "${replaced_module}"

echo 'Keeping it if it is older than what that version has archived'
mv "${archived_module}.old" "${replaced_module}"
interrupt_replace_test
rm "${archived_module%/*}/.installing"
touch -d '1 day ago' "${replaced_module}"
run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Running depmod... done.
Undoing an install of dkms_replace_test for kernel ${KERNEL_VER} (${KERNEL_ARCH}) that was interrupted.
Warning: Not restoring ${replaced_module}, as there is a different one now.
The archived original module is left in ${archived_module}.old
Running depmod... done.
Module ${replaced_module} already installed at version 2.0, override by specifying --force

Error! Installation aborted.
EOF
cmp "${built_module}" "${replaced_module}"

mv "${archived_module}.old" "${replaced_module}"
depmod "${KERNEL_VER}"
rm -r /var/lib/dkms/dkms_replace_test/original_module
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Removing and unbuilding it while depmod fails'
dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
create_failing_command depmod '*'
PATH="${tmpdir}:${PATH}" run_with_expected_error 1 dkms remove -k "${KERNEL_VER}" -k "${KERNEL_VER}-other" -m dkms_replace_test -v 2.0 << EOF
Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting ${replaced_module}
Restoring archived original module ${replaced_module}
Running depmod...(bad exit status: 1)
Failed command:
do_depmod ${KERNEL_VER}

Module dkms_replace_test/2.0 is not installed for kernel ${KERNEL_VER}-other (${KERNEL_ARCH}). Skipping...
Module dkms_replace_test/2.0 is not built for kernel ${KERNEL_VER}-other (${KERNEL_ARCH}). Skipping...

EOF
PATH="${tmpdir}:${PATH}" run_with_expected_error 1 dkms unbuild -k "${KERNEL_VER}" -k "${KERNEL_VER}-other" -m dkms_replace_test -v 2.0 << EOF
Running depmod...(bad exit status: 1)
Failed command:
do_depmod ${KERNEL_VER}
Module dkms_replace_test/2.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Module dkms_replace_test/2.0 is not installed for kernel ${KERNEL_VER}-other (${KERNEL_ARCH}). Skipping...
Module dkms_replace_test/2.0 is not built for kernel ${KERNEL_VER}-other (${KERNEL_ARCH}). Skipping...
EOF
rm "${tmpdir}/depmod"
run_status_with_expected_output 'dkms_replace_test' << EOF
dkms_replace_test/2.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF
run_with_expected_output dkms unbuild -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Running depmod... done.
Module dkms_replace_test/2.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
EOF
run_status_with_expected_output 'dkms_replace_test' << EOF
dkms_replace_test/2.0: added
EOF

echo 'Running dkms autoinstall'
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
${SIGNING_PROLOGUE}
Autoinstall of module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Building module(s)... done.${SIGNING_MESSAGE}
Found pre-existing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}, archiving for uninstallation
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Autoinstall on ${KERNEL_VER} succeeded for module(s) dkms_test dkms_replace_test.
EOF
run_status_with_expected_output 'dkms_replace_test' << EOF
dkms_replace_test/2.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed (Original modules exist)
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed (Differences between built and installed modules)
EOF

echo 'Running dkms autoinstall again'
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
EOF
run_status_with_expected_output 'dkms_replace_test' << EOF
dkms_replace_test/2.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed (Original modules exist)
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed (Differences between built and installed modules)
EOF

echo 'Removing the replacement test module'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Restoring archived original module /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Deleting module dkms_replace_test/2.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_replace_test' << EOF
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Removing the to-be-replaced test module'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Deleting module dkms_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_replace_test' << EOF
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF

echo 'Removing the kernel after an installation was interrupted'
mkdir -p "${replaced_module%/*}"
echo 'original module' > "${replaced_module}"
dkms build -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > /dev/null
interrupt_replace_test
create_failing_command mv "*\\ ${replaced_module}"
PATH="${tmpdir}:${PATH}" run_with_expected_error 14 dkms kernel_prerm -k "${KERNEL_VER}" << EOF
Undoing an install of dkms_replace_test for kernel ${KERNEL_VER} (${KERNEL_ARCH}) that was interrupted.
Restoring archived original module ${replaced_module}
mv: simulated error
Warning: The original module is still in ${archived_module}

Error! Cannot undo a previous install that is incomplete.
Fix the cause shown above, then try again.
Running depmod... done.

Error! dkms kernel_prerm for kernel ${KERNEL_VER} (${KERNEL_ARCH}) failed for module(s) dkms_replace_test(6).
EOF
rm "${tmpdir}/mv"
# This does not need the source of the module
mv /usr/src/dkms_replace_test-2.0 "${tmpdir}/"
run_with_expected_output dkms kernel_prerm -k "${KERNEL_VER}" << EOF
Undoing an install of dkms_replace_test for kernel ${KERNEL_VER} (${KERNEL_ARCH}) that was interrupted.
Restoring archived original module ${replaced_module}
dkms: removing module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Module dkms_replace_test/2.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Running depmod... done.
EOF
mv "${tmpdir}/dkms_replace_test-2.0" /usr/src/
if [[ $(< "${replaced_module}") != 'original module' || -e ${archived_module%/*} ]]; then
    echo >&2 "Error: ${replaced_module} was not restored"
    exit 1
fi
dkms remove -m dkms_replace_test -v 2.0 --all > /dev/null
rm -r "${replaced_module%/*}"
depmod "${KERNEL_VER}"

remove_module_source_tree /usr/src/dkms_test-1.0 /usr/src/dkms_replace_test-2.0

echo 'Checking that the environment is clean again'
check_no_dkms_test

fi  # replace tests

if [[ ! $only || $only = collisions ]]; then

############################################################################
echo '*** Testing replacement of multiple pre-existing modules'
############################################################################

# A kernel package can ship the same module more than once, e.g. in the
# kernel tree and in an out-of-tree driver stack under /updates. All copies
# have to be moved away on install, otherwise depmod may prefer one of them
# over the module installed by dkms. They are all put back on uninstall.

COLLISION_DIRS=(
    "/lib/modules/${KERNEL_VER}/kernel/drivers/dkms_collision"
    "/lib/modules/${KERNEL_VER}/updates/dkms_collision"
)

echo 'Building the to-be-replaced test module'
run_with_expected_output dkms add test/dkms_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_test-1.0
set_signing_message "dkms_test" "1.0"
run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
EOF

echo 'Placing two copies of the to-be-replaced test module in the kernel tree'
for dir in "${COLLISION_DIRS[@]}"; do
    mkdir -p "${dir}"
    cp "/var/lib/dkms/dkms_test/1.0/${KERNEL_VER}/${KERNEL_ARCH}/module/dkms_test.ko${mod_compression_ext}" "${dir}/"
done
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_test/1.0 completely from the DKMS tree.
EOF
remove_module_source_tree /usr/src/dkms_test-1.0

echo 'Adding, building and installing the replacement test module'
run_with_expected_output dkms add test/dkms_replace_test-2.0 << EOF
Creating symlink /var/lib/dkms/dkms_replace_test/2.0/source -> /usr/src/dkms_replace_test-2.0
EOF
check_module_source_tree_created /usr/src/dkms_replace_test-2.0
set_signing_message "dkms_replace_test" "2.0" "dkms_test"
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
Multiple original modules exist, all of them will be put back in place during a later uninstall
All instances will be stored in /var/lib/dkms/dkms_replace_test/original_module/${KERNEL_VER}/${KERNEL_ARCH}/collisions/
Multiple same named modules! 2 named dkms_test.ko${mod_compression_ext} in /lib/modules/${KERNEL_VER}/
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_replace_test' << EOF
dkms_replace_test/2.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed (Original modules exist)
EOF
for dir in "${COLLISION_DIRS[@]}"; do
    if [[ -e "${dir}/dkms_test.ko${mod_compression_ext}" ]]; then
        echo >&2 "Error: ${dir}/dkms_test.ko${mod_compression_ext} was not archived"
        exit 1
    fi
done

# The archived copies are restored in no particular order
# Use `sort` so we can reliably diff
echo 'Removing the replacement test module'
dkms remove -k "${KERNEL_VER}" -m dkms_replace_test -v 2.0 > test_cmd_output.log 2>&1
generalize_expected_output test_cmd_output.log
sort -o test_cmd_output.log test_cmd_output.log
sort > test_cmd_expected_output.log << EOF
Module dkms_replace_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Restoring archived original module ${COLLISION_DIRS[0]}/dkms_test.ko${mod_compression_ext}
Restoring archived original module ${COLLISION_DIRS[1]}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Deleting module dkms_replace_test/2.0 completely from the DKMS tree.
EOF
if ! diff -U3 test_cmd_expected_output.log test_cmd_output.log ; then
    echo >&2 "Error: unexpected output from: dkms remove"
    exit 1
fi
rm test_cmd_expected_output.log test_cmd_output.log
for dir in "${COLLISION_DIRS[@]}"; do
    if ! [[ -f "${dir}/dkms_test.ko${mod_compression_ext}" ]]; then
        echo >&2 "Error: ${dir}/dkms_test.ko${mod_compression_ext} was not restored"
        exit 1
    fi
done
run_status_with_expected_output 'dkms_replace_test' << EOF
EOF

echo 'Removing the copies of the to-be-replaced test module from the kernel tree'
rm -rf "${COLLISION_DIRS[@]}"
depmod "${KERNEL_VER}"

remove_module_source_tree /usr/src/dkms_replace_test-2.0

echo 'Checking that the environment is clean again'
check_no_dkms_test

fi  # collisions tests

if [[ ! $only || $only = partial ]]; then

############################################################################
echo '*** Testing uninstall of a partially installed package'
############################################################################

# dkms_partial_test has two modules. The kernel already has the first one, so
# only the second one gets installed, and only that one may be removed later.

kernel_module="/lib/modules/${KERNEL_VER}/kernel/extra/dkms_test.ko${mod_compression_ext}"

echo 'Building the module that the kernel already has'
run_with_expected_output dkms add test/dkms_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_test-1.0
set_signing_message "dkms_test" "1.0"
run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
EOF
mkdir -p "${kernel_module%/*}"
cp "/var/lib/dkms/dkms_test/1.0/${KERNEL_VER}/${KERNEL_ARCH}/module/dkms_test.ko${mod_compression_ext}" "${kernel_module}"
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_test/1.0 completely from the DKMS tree.
EOF
remove_module_source_tree /usr/src/dkms_test-1.0

echo 'Installing the partial test module'
run_with_expected_output dkms add test/dkms_partial_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_partial_test/1.0/source -> /usr/src/dkms_partial_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_partial_test-1.0
set_signing_message "dkms_partial_test" "1.0" "dkms_test"
SIGNING_MESSAGE_1="${SIGNING_MESSAGE}"
set_signing_message "dkms_partial_test" "1.0"
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE_1}${SIGNING_MESSAGE}
Module ${kernel_module} already installed at version 1.0, override by specifying --force
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_partial_test.ko${mod_compression_ext}
Running depmod... done.
EOF
check_installed_module_present dkms_partial_test

echo 'Uninstalling the partial test module'
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 << EOF
Module dkms_partial_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_partial_test.ko${mod_compression_ext}
Running depmod... done.
EOF
check_installed_module_absent dkms_partial_test
if ! [[ -f ${kernel_module} ]]; then
    echo >&2 "Error: ${kernel_module} was removed, but dkms did not install it"
    exit 1
fi

echo 'Uninstalling a module that was replaced after it was installed'
installed_module="/lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_partial_test.ko${mod_compression_ext}"
# Without modinfo, dkms cannot tell which version that is
for state in replaced unknown; do
    run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 << EOF
Module ${kernel_module} already installed at version 1.0, override by specifying --force
Installing ${installed_module}
Running depmod... done.
EOF
    cp "${kernel_module}" "${installed_module}"
    [[ ${state} = replaced ]] || create_failing_command modinfo '*'
    PATH="${tmpdir}:${PATH}" run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 << EOF
Module dkms_partial_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Keeping ${installed_module}, as it cannot be identified as ours.
Running depmod... done.
EOF
    if ! cmp "${kernel_module}" "${installed_module}"; then
        echo >&2 "Error: a module was removed that is not the one installed by dkms (${state})"
        exit 1
    fi
    rm -f "${installed_module}" "${tmpdir}/modinfo"
done

echo 'Uninstalling it after it was built again'
# This is another build, which does not even have that module anymore
dkms install -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 > /dev/null 2>&1
cp /usr/src/dkms_partial_test-1.0/dkms.conf "${tmpdir}/dkms.conf"
sed -i '/\[1\]=/d' /usr/src/dkms_partial_test-1.0/dkms.conf
dkms build --force -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 > /dev/null 2>&1
dkms uninstall -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 > /dev/null
mv "${tmpdir}/dkms.conf" /usr/src/dkms_partial_test-1.0/dkms.conf
dkms build --force -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 > /dev/null 2>&1
if [[ -e ${installed_module} || ! -e ${kernel_module} ]]; then
    echo >&2 "Error: ${installed_module} was not removed, or ${kernel_module} was, but dkms did not install it"
    exit 1
fi

echo 'Uninstalling a module that has another one next to it'
# That one has the same version, but a different compression suffix. It may
# belong to a package, no matter what has happened to the one from dkms.
other_module="${installed_module%.ko*}.ko"
other_compression=()
case "${mod_compression_ext}" in
    .gz)  other_compression=(gzip -dc) ;;
    .xz)  other_compression=(xz -dc) ;;
    .zst) other_compression=(zstd -dqc) ;;
    *)    other_compression=(gzip -c); other_module+=".gz" ;;
esac
for state in installed replaced deleted recompressed; do
    next_module="${other_module}"
    dkms install -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 > /dev/null 2>&1
    if [[ ${state} = recompressed && ${next_module} = *.ko ]]; then
        # Not the one that the modules of this kernel have
        [[ ${mod_compression_ext} = .gz ]] && next_module+=".xz" || next_module+=".gz"
    fi
    "${other_compression[@]}" < "${installed_module}" > "${next_module}"
    result="Module ${installed_module##*/} was not found within /lib/modules/${KERNEL_VER}/
Warning: There is still ${next_module}, which was not installed by dkms_partial_test/1.0.
It may be the one that gets loaded. If it is the same module, for example decompressed, delete it."
    case "${state}" in
        installed) result="Deleting ${installed_module}" ;;
        replaced)
            cp "${kernel_module}" "${installed_module}"
            result="Keeping ${installed_module}, as it cannot be identified as ours.${result#*/"${KERNEL_VER}"/}"
            ;;
        *)         rm "${installed_module}" ;;
    esac
    run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 << EOF
Module dkms_partial_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
${result}
Running depmod... done.
EOF
    if ! [[ -f ${next_module} ]]; then
        echo >&2 "Error: ${next_module} was removed, but dkms did not install it"
        exit 1
    fi
    rm -f "${next_module}" "${installed_module}"
done

echo 'Repeating an uninstallation that has failed'
built_module="/var/lib/dkms/dkms_partial_test/1.0/${KERNEL_VER}/${KERNEL_ARCH}/module/${installed_module##*/}"
# Takes the arguments of create_failing_command
failed_uninstall() {
    create_failing_command "$@"
    if PATH="${tmpdir}:${PATH}" dkms uninstall -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 > /dev/null 2>&1; then
        echo >&2 'Error: the uninstallation did not fail'
        exit 1
    fi
    rm "${tmpdir}/$1"
}
# Another DKMS package has archived our module, and puts it back before this gets
# repeated. The result has to be the same as if it did not fail.
archived_module="/var/lib/dkms/dkms_partial_test/original_module/${KERNEL_VER}/${KERNEL_ARCH}/${installed_module##*/}"
for state in missing late original replaced; do
    restored=""
    if [[ ${state} != missing ]]; then
        mkdir -p "${installed_module%/*}"
        cp "${kernel_module}" "${installed_module}"
        # If it has given up on the original one, there is only ours
        [[ ${state} = late ]] || restored="
Restoring archived original module ${installed_module}"
    fi
    dkms install -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 > /dev/null 2>&1
    mv "${installed_module}" "${tmpdir}/archived_module"
    case "${state}" in
        missing)  failed_uninstall rm '*/.installing' ;;
        original) failed_uninstall mv "*\\ ${installed_module}" ;;
        late|replaced)
            echo 'not a module' > "${installed_module}"
            if [[ ${state} = late ]]; then
                failed_uninstall rm "*\\ ${archived_module}.origin"
            else
                failed_uninstall mv '*/.installing'
            fi
            ;;
    esac
    mkdir -p "${installed_module%/*}"
    mv "${tmpdir}/archived_module" "${installed_module}"
    run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 << EOF
Module dkms_partial_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Finishing an uninstall that was interrupted.${restored}
Running depmod... done.
Module dkms_partial_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
EOF
    if [[ ${state} = late ]]; then
        cmp "${built_module}" "${installed_module}"
        cmp "${kernel_module}" "${archived_module}.old"
        rm "${archived_module}.old"
    fi
done
if ! cmp "${kernel_module}" "${installed_module}"; then
    echo >&2 "Error: ${installed_module} was not restored"
    exit 1
fi
# If there is still another module when nothing is left to repeat, give up on the
# original one. If that gets interrupted, finish it.
dkms install -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 > /dev/null 2>&1
echo 'not a module' > "${installed_module}"
# shellcheck disable=SC2016
failed_uninstall rm '*/dkms_partial_test/kernel-*' "$(command -v rm)"' "$@"; kill -KILL $PPID; exit 1'
dkms uninstall -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 > /dev/null 2>&1
if [[ $(cat "${installed_module}") != 'not a module' || $(ls -A "${archived_module%/*}") != "${installed_module##*/}.old" ]]; then
    echo >&2 'Error: the uninstallation was not finished'
    ls -A "${archived_module%/*}" >&2
    exit 1
fi
cmp "${kernel_module}" "${archived_module}.old"
rm "${installed_module}" "${archived_module}.old"
# A module that is there again is not ours, even if it is the same. It can be the
# original one, or the one from a package.
for state in restored recorded unrecorded moved killed installed; do
    mkdir -p "${installed_module%/*}"
    [[ ${state} = installed ]] || cp "${built_module}" "${installed_module}"
    dkms install --force -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 > /dev/null 2>&1
    # With ours still archived by another DKMS package
    [[ ${state} != restored && ${state} != recorded && ${state} != killed ]] || rm "${installed_module}"
    # Older versions did not write down what they installed
    [[ ${state} != unrecorded && ${state} != moved ]] || rm "${built_module%/module/*}/.installed_modules"
    # If they got interrupted, they had only put back the original module
    [[ ${state} != moved ]] || mv "${archived_module}" "${installed_module}"
    if [[ ${state} = killed ]]; then
        # Before it could delete the note on where the original module was. Both
        # are from the same second.
        touch -d '2024-01-01 00:00:00.3' "${archived_module}"
        touch -d '2024-01-01 00:00:00.6' "${archived_module}.origin"
        # shellcheck disable=SC2016
        failed_uninstall rm '*\ /var/*/original_module/*.origin' "$(command -v rm)"' "$1" "$2"; kill -KILL $PPID; exit 1'
    elif [[ ${state} = recorded ]]; then
        failed_uninstall head '*.origin'
    elif [[ ${state} = moved ]]; then
        # If it cannot find out whose module it is, it must not delete it
        failed_uninstall find '*-name\ *.origin'
        failed_uninstall head '*.origin'
        # And then only dkms.conf tells what it has installed
        mv /usr/src/dkms_partial_test-1.0/dkms.conf "${tmpdir}/"
        run_with_expected_error 4 dkms uninstall -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 << EOF
Running depmod... done.
Module dkms_partial_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):

Error! Could not locate dkms.conf file.
File: /var/lib/dkms/dkms_partial_test/1.0/source/dkms.conf does not exist.
EOF
        mv "${tmpdir}/dkms.conf" /usr/src/dkms_partial_test-1.0/
    fi
    failed_uninstall rm '*/.installing'
    [[ ${state} != installed ]] || { mkdir -p "${installed_module%/*}" && cp "${built_module}" "${installed_module}"; }
    dkms uninstall -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 > /dev/null
    if ! [[ -f ${installed_module} && -f ${kernel_module} ]]; then
        echo >&2 "Error: ${installed_module} or ${kernel_module} was removed, but dkms did not install it"
        exit 1
    fi
    rm "${installed_module}"
done
# If somebody has deleted the archived one, the module there is still ours
mkdir -p "${installed_module%/*}"
cp "${kernel_module}" "${installed_module}"
dkms install -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 > /dev/null 2>&1
rm "${archived_module}"
# But one that is not in the directory of this kernel is not
cp "${built_module}" "${tmpdir}/"
echo "- ${tmpdir}/${built_module##*/}" >> "${built_module%/module/*}/.installed_modules"
create_localized_stat
PATH="${tmpdir}:${PATH}" dkms uninstall -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 > /dev/null
rm "${tmpdir}/stat"
if [[ -e ${installed_module} || ! -e ${tmpdir}/${built_module##*/} ]]; then
    echo >&2 "Error: ${installed_module} was not deleted, or another file was"
    exit 1
fi
rm "${tmpdir}/${built_module##*/}"
# Archived by an older version, without writing down where it was
export ADDON_MODULES_DIR="kernel/extra"
older_module="${kernel_module%/*}/${built_module##*/}"
cp "${built_module}" "${older_module}"
dkms install --force -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 > /dev/null 2>&1
rm "/var/lib/dkms/dkms_partial_test/original_module/${KERNEL_VER}/${KERNEL_ARCH}/${older_module##*/}.origin"
failed_uninstall rm '*/.installing'
dkms uninstall -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 > /dev/null
if ! [[ -f ${older_module} ]]; then
    echo >&2 "Error: ${older_module} was removed, but dkms did not install it"
    exit 1
fi
rm "${older_module}"
unset ADDON_MODULES_DIR

# Where dkms installs to the location from dkms.conf, both modules have the
# same path and only the record can tell whose module it is.
if [[ $expected_dest_loc != kernel/extra ]]; then
    echo 'Uninstalling a module installed by a dkms version that did not record it'
    run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 << EOF
Module ${kernel_module} already installed at version 1.0, override by specifying --force
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_partial_test.ko${mod_compression_ext}
Running depmod... done.
EOF
    rm "/var/lib/dkms/dkms_partial_test/1.0/${KERNEL_VER}/${KERNEL_ARCH}/.installed_modules"
    "${other_compression[@]}" < "${installed_module}" > "${other_module}"
    run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 << EOF
Module dkms_partial_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Module dkms_test.ko${mod_compression_ext} was not found within /lib/modules/${KERNEL_VER}/
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_partial_test.ko${mod_compression_ext}
Running depmod... done.
EOF
    check_installed_module_absent dkms_partial_test
    if ! [[ -f ${kernel_module} && -f ${other_module} ]]; then
        echo >&2 "Error: ${kernel_module} or ${other_module} was removed, but dkms did not install it"
        exit 1
    fi
    rm "${other_module}"

    # A link to an identical module is not ours either
    dkms install -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 > /dev/null 2>&1
    rm "${installed_module}" "${built_module%/module/*}/.installed_modules"
    cp "${built_module}" "${tmpdir}/linked_module"
    ln -s "${tmpdir}/linked_module" "${older_module}"
    dkms uninstall -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 > /dev/null
    if [[ ! -L ${older_module} ]]; then
        echo >&2 "Error: ${older_module} was removed, but dkms did not install it"
        exit 1
    fi
    rm "${older_module}" "${tmpdir}/linked_module"
fi

echo 'Upgrading it although dkms remove has failed'
# If this happens in the prerm script of a package, dpkg goes on, and deletes the
# source of the old version
for state in recorded unrecorded; do
    # Like above, only the record can tell whose module it is
    [[ ${state} = recorded || $expected_dest_loc != kernel/extra ]] || continue
    mkdir -p "${installed_module%/*}"
    cp "${kernel_module}" "${installed_module}"
    dkms install -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 > /dev/null 2>&1
    # Older versions did not write down what they installed
    [[ ${state} = recorded ]] || rm "${built_module%/module/*}/.installed_modules"
    create_failing_command mv "*\\ ${installed_module}"
    if PATH="${tmpdir}:${PATH}" dkms remove -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 > /dev/null 2>&1; then
        echo >&2 'Error: the removal did not fail'
        exit 1
    fi
    rm "${tmpdir}/mv"
    mv /usr/src/dkms_partial_test-1.0 /usr/src/dkms_partial_test-2.0
    sed -i 's/"1.0"/"2.0"/' /usr/src/dkms_partial_test-2.0/{dkms.conf,dkms_partial_test.c}
    dkms install -k "${KERNEL_VER}" -m dkms_partial_test -v 2.0 > /dev/null 2>&1
    check_installed_module_present dkms_partial_test
    dkms remove -k "${KERNEL_VER}" -m dkms_partial_test -v 2.0 > /dev/null
    if ! cmp "${kernel_module}" "${installed_module}"; then
        echo >&2 "Error: ${installed_module} was not restored"
        exit 1
    fi
    rm "${installed_module}"
    mv /usr/src/dkms_partial_test-2.0 /usr/src/dkms_partial_test-1.0
    sed -i 's/"2.0"/"1.0"/' /usr/src/dkms_partial_test-1.0/{dkms.conf,dkms_partial_test.c}
done

echo 'Removing a module from dkms.conf after it was installed'
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 << EOF
Module ${kernel_module} already installed at version 1.0, override by specifying --force
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_partial_test.ko${mod_compression_ext}
Running depmod... done.
EOF
sed -i '/\[1\]=/d' /usr/src/dkms_partial_test-1.0/dkms.conf
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_partial_test -v 1.0 << EOF
Module dkms_partial_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_partial_test.ko${mod_compression_ext}
Running depmod... done.

Deleting module dkms_partial_test/1.0 completely from the DKMS tree.
EOF
check_installed_module_absent dkms_partial_test
if ! [[ -f ${kernel_module} ]]; then
    echo >&2 "Error: ${kernel_module} was removed, but dkms did not install it"
    exit 1
fi

echo 'Removing the module that the kernel already has'
rm -f "${kernel_module}"
depmod "${KERNEL_VER}"

remove_module_source_tree /usr/src/dkms_partial_test-1.0

echo 'Checking that the environment is clean again'
check_no_dkms_test

fi  # partial tests

if [[ ! $only || $only = multiple ]]; then

############################################################################
echo '*** Testing more dkms features'
############################################################################

echo 'Adding test module with patches'
run_with_expected_output dkms add test/dkms_patches_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_patches_test/1.0/source -> /usr/src/dkms_patches_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_patches_test-1.0
run_status_with_expected_output 'dkms_patches_test' << EOF
dkms_patches_test/1.0: added
EOF

echo 'Building and installing the test module with patches'
set_signing_message "dkms_patches_test" "1.0"
SIGNING_MESSAGE_patches="$SIGNING_MESSAGE"
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_patches_test -v 1.0 << EOF
${SIGNING_PROLOGUE}
Applying patch patch1.patch... done.
Applying patch subdir/patch2.patch... done.
Building module(s)... done.${SIGNING_MESSAGE_patches}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_patches_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_patches_test' << EOF
dkms_patches_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Unbuilding the test module with patches'
run_with_expected_output dkms unbuild -k "${KERNEL_VER}" -m dkms_patches_test -v 1.0 << EOF
Module dkms_patches_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_patches_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_patches_test' << EOF
dkms_patches_test/1.0: added
EOF

echo 'Adding test module with pre/post scripts'
run_with_expected_output dkms add test/dkms_scripts_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_scripts_test/1.0/source -> /usr/src/dkms_scripts_test-1.0
Running the post_add script:
EOF
check_module_source_tree_created /usr/src/dkms_scripts_test-1.0
run_status_with_expected_output 'dkms_scripts_test' << EOF
dkms_scripts_test/1.0: added
EOF

echo 'Building and installing the test module with pre/post scripts'
set_signing_message "dkms_scripts_test" "1.0"
SIGNING_MESSAGE_scripts="$SIGNING_MESSAGE"
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_scripts_test -v 1.0 << EOF
${SIGNING_PROLOGUE}
Running the pre_build script... done.
Building module(s)... done.${SIGNING_MESSAGE_scripts}
Running the post_build script... done.
Running the pre_install script:
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_scripts_test.ko${mod_compression_ext}
Running the post_install script:
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_scripts_test' << EOF
dkms_scripts_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Unbuilding the test module with pre/post scripts'
run_with_expected_output dkms unbuild -k "${KERNEL_VER}" -m dkms_scripts_test -v 1.0 << EOF
Module dkms_scripts_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_scripts_test.ko${mod_compression_ext}
Running the post_remove script:
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_scripts_test' << EOF
dkms_scripts_test/1.0: added
EOF

echo 'Testing patches override from /etc/dkms'
mkdir -p /etc/dkms/dkms_patches_test/patches/subdir
cp test/dkms_patches_test-1.0/patches/patch1.patch /etc/dkms/dkms_patches_test/patches/patch1.patch
cp test/dkms_patches_test-1.0/patches/subdir/patch2.patch /etc/dkms/dkms_patches_test/patches/subdir/patch2.patch
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_patches_test -v 1.0 << EOF
${SIGNING_PROLOGUE}
Applying patch patch1.patch... done.
Applying patch subdir/patch2.patch... done.
Building module(s)... done.${SIGNING_MESSAGE_patches}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_patches_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_patches_test' << EOF
dkms_patches_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Unbuilding the test module with patches override'
run_with_expected_output dkms unbuild -k "${KERNEL_VER}" -m dkms_patches_test -v 1.0 << EOF
Module dkms_patches_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_patches_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_patches_test' << EOF
dkms_patches_test/1.0: added
EOF
rm -rf /etc/dkms/dkms_patches_test

echo 'Testing scripts override from /etc/dkms'
mkdir -p /etc/dkms/dkms_scripts_test
cat > /etc/dkms/dkms_scripts_test/script.sh << 'SCRIPTEOF'
#!/bin/sh
echo "override $*"
exit 0
SCRIPTEOF
chmod +x /etc/dkms/dkms_scripts_test/script.sh
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_scripts_test -v 1.0 << EOF
${SIGNING_PROLOGUE}
Running the pre_build script... done.
Building module(s)... done.${SIGNING_MESSAGE_scripts}
Running the post_build script... done.
Running the pre_install script:
override pre_install
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_scripts_test.ko${mod_compression_ext}
Running the post_install script:
override post_install
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_scripts_test' << EOF
dkms_scripts_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Unbuilding the test module with scripts override'
run_with_expected_output dkms unbuild -k "${KERNEL_VER}" -m dkms_scripts_test -v 1.0 << EOF
Module dkms_scripts_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_scripts_test.ko${mod_compression_ext}
Running the post_remove script:
override post_remove
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_scripts_test' << EOF
dkms_scripts_test/1.0: added
EOF
rm -rf /etc/dkms/dkms_scripts_test

echo 'Adding noisy test module'
run_with_expected_output dkms add test/dkms_noisy_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_noisy_test/1.0/source -> /usr/src/dkms_noisy_test-1.0
Running the post_add script:
/var/lib/dkms/dkms_noisy_test/1.0/source/script.sh post_add
post_add: line 1
post_add: line 2/stderr
post_add: line 3
post_add: line 4/stderr
post_add: line 5
EOF
check_module_source_tree_created /usr/src/dkms_noisy_test-1.0
run_status_with_expected_output 'dkms_noisy_test' << EOF
dkms_noisy_test/1.0: added
EOF

echo 'Building and installing the noisy test module'
set_signing_message "dkms_noisy_test" "1.0"
SIGNING_MESSAGE_noisy="$SIGNING_MESSAGE"
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_noisy_test -v 1.0 << EOF
${SIGNING_PROLOGUE}
Applying patch patch2.patch... done.
Applying patch patch1.patch... done.
Running the pre_build script... done.
Building module(s)... done.${SIGNING_MESSAGE_noisy}
Running the post_build script... done.
Running the pre_install script:
/var/lib/dkms/dkms_noisy_test/1.0/source/script.sh pre_install
pre_install: line 1
pre_install: line 2/stderr
pre_install: line 3
pre_install: line 4/stderr
pre_install: line 5
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_noisy_test.ko${mod_compression_ext}
Running the post_install script:
/var/lib/dkms/dkms_noisy_test/1.0/source/script.sh post_install
post_install: line 1
post_install: line 2/stderr
post_install: line 3
post_install: line 4/stderr
post_install: line 5
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_noisy_test' << EOF
dkms_noisy_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Checking make.log content'
check_make_log_content "/var/lib/dkms/dkms_noisy_test/1.0/${KERNEL_VER}/${KERNEL_ARCH}/log/make.log" << EOF
DKMS (${DKMS_VERSION}) make.log for dkms_noisy_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
<timestamp>

Applying patch patch2.patch
# command: patch -p1 < ./patches/patch2.patch
patching file Makefile
patching file dkms_noisy_test.c

# exit code: 0
# elapsed time: <hh:mm:ss>
----------------------------------------------------------------

Applying patch patch1.patch
# command: patch -p1 < ./patches/patch1.patch
patching file Makefile
Hunk #1 succeeded at 3 (offset 2 lines).
patching file dkms_noisy_test.c
Hunk #1 succeeded at 18 (offset 2 lines).

# exit code: 0
# elapsed time: <hh:mm:ss>
----------------------------------------------------------------

Running the pre_build script
# command: cd /var/lib/dkms/dkms_noisy_test/1.0/build/ && /var/lib/dkms/dkms_noisy_test/1.0/build/script.sh pre_build
/var/lib/dkms/dkms_noisy_test/1.0/build/script.sh pre_build
pre_build: line 1
pre_build: line 2/stderr
pre_build: line 3
pre_build: line 4/stderr
pre_build: line 5

# exit code: 0
# elapsed time: <hh:mm:ss>
----------------------------------------------------------------

Building module(s)
# command: make -j1 KERNELRELEASE=${KERNEL_VER} -C /lib/modules/${KERNEL_VER}/build M=/var/lib/dkms/dkms_noisy_test/1.0/build
  CC      dkms_noisy_test.o
  CC      dkms_noisy_test.mod.o
  LD      dkms_noisy_test.ko

# exit code: 0
# elapsed time: <hh:mm:ss>
----------------------------------------------------------------

Running the post_build script
# command: cd /var/lib/dkms/dkms_noisy_test/1.0/build/ && /var/lib/dkms/dkms_noisy_test/1.0/build/script.sh post_build
/var/lib/dkms/dkms_noisy_test/1.0/build/script.sh post_build
post_build: line 1
post_build: line 2/stderr
post_build: line 3
post_build: line 4/stderr
post_build: line 5

# exit code: 0
# elapsed time: <hh:mm:ss>
----------------------------------------------------------------
EOF

echo 'Unbuilding the noisy test module'
run_with_expected_output dkms unbuild -k "${KERNEL_VER}" -m dkms_noisy_test -v 1.0 << EOF
Module dkms_noisy_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_noisy_test.ko${mod_compression_ext}
Running the post_remove script:
/var/lib/dkms/dkms_noisy_test/1.0/source/script.sh post_remove
post_remove: line 1
post_remove: line 2/stderr
post_remove: line 3
post_remove: line 4/stderr
post_remove: line 5
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_noisy_test' << EOF
dkms_noisy_test/1.0: added
EOF

# neither remove the modules here nor run check_no_dkms_test,
# keep them added for the next part

############################################################################
echo '*** Testing multiple dkms modules'
############################################################################

echo 'Adding test module with dependencies'
run_with_expected_output dkms add test/dkms_dependencies_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_dependencies_test/1.0/source -> /usr/src/dkms_dependencies_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_dependencies_test-1.0
run_status_with_expected_output 'dkms_dependencies_test' << EOF
dkms_dependencies_test/1.0: added
EOF

echo 'Adding build-exclusive test module'
run_with_expected_output dkms add test/dkms_build_exclusive_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_build_exclusive_test/1.0/source -> /usr/src/dkms_build_exclusive_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_build_exclusive_test-1.0
run_status_with_expected_output 'dkms_build_exclusive_test' << EOF
dkms_build_exclusive_test/1.0: added
EOF

echo 'Adding noautoinstall test module'
run_with_expected_output dkms add test/dkms_noautoinstall_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_noautoinstall_test/1.0/source -> /usr/src/dkms_noautoinstall_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_noautoinstall_test-1.0
run_status_with_expected_output 'dkms_noautoinstall_test' << EOF
dkms_noautoinstall_test/1.0: added
EOF

echo 'Adding test module'
run_with_expected_output dkms add test/dkms_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_test-1.0
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

echo "Running dkms autoinstall with multiple modules"
set_signing_message "dkms_dependencies_test" "1.0"
SIGNING_MESSAGE_dependencies="$SIGNING_MESSAGE"
set_signing_message "dkms_test" "1.0"
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
${SIGNING_PROLOGUE}
Autoinstall of module dkms_build_exclusive_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Warning: The /var/lib/dkms/dkms_build_exclusive_test/1.0/${KERNEL_VER}/${KERNEL_ARCH}/dkms.conf
for module dkms_build_exclusive_test/1.0 includes BUILD_EXCLUSIVE directives
which do not match this kernel/arch/config for any modules.
This indicates that it should not be built.

Autoinstall of module dkms_noisy_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Applying patch patch2.patch... done.
Applying patch patch1.patch... done.
Running the pre_build script... done.
Building module(s)... done.${SIGNING_MESSAGE_noisy}
Running the post_build script... done.
Running the pre_install script:
/var/lib/dkms/dkms_noisy_test/1.0/source/script.sh pre_install
pre_install: line 1
pre_install: line 2/stderr
pre_install: line 3
pre_install: line 4/stderr
pre_install: line 5
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_noisy_test.ko${mod_compression_ext}
Running the post_install script:
/var/lib/dkms/dkms_noisy_test/1.0/source/script.sh post_install
post_install: line 1
post_install: line 2/stderr
post_install: line 3
post_install: line 4/stderr
post_install: line 5
Running depmod... done.

Autoinstall of module dkms_patches_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Applying patch patch1.patch... done.
Applying patch subdir/patch2.patch... done.
Building module(s)... done.${SIGNING_MESSAGE_patches}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_patches_test.ko${mod_compression_ext}
Running depmod... done.

Autoinstall of module dkms_scripts_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Running the pre_build script... done.
Building module(s)... done.${SIGNING_MESSAGE_scripts}
Running the post_build script... done.
Running the pre_install script:
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_scripts_test.ko${mod_compression_ext}
Running the post_install script:
Running depmod... done.

Autoinstall of module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Building module(s)... done.${SIGNING_MESSAGE}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Autoinstall of module dkms_dependencies_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Building module(s)... done.${SIGNING_MESSAGE_dependencies}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_dependencies_test.ko${mod_compression_ext}
Running depmod... done.

Autoinstall on ${KERNEL_VER} succeeded for module(s) dkms_noisy_test dkms_patches_test dkms_scripts_test dkms_test dkms_dependencies_test.
Autoinstall on ${KERNEL_VER} was skipped for module(s) dkms_build_exclusive_test.
EOF
run_status_with_expected_output 'dkms_patches_test' << EOF
dkms_patches_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
run_status_with_expected_output 'dkms_scripts_test' << EOF
dkms_scripts_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
run_status_with_expected_output 'dkms_noisy_test' << EOF
dkms_noisy_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
run_status_with_expected_output 'dkms_dependencies_test' << EOF
dkms_dependencies_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
run_status_with_expected_output 'dkms_build_exclusive_test' << EOF
dkms_build_exclusive_test/1.0: added
EOF
run_status_with_expected_output 'dkms_noautoinstall_test' << EOF
dkms_noautoinstall_test/1.0: added
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo "Running dkms autoinstall again with multiple modules"
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
${SIGNING_PROLOGUE}
Autoinstall of module dkms_build_exclusive_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Warning: The /var/lib/dkms/dkms_build_exclusive_test/1.0/${KERNEL_VER}/${KERNEL_ARCH}/dkms.conf
for module dkms_build_exclusive_test/1.0 includes BUILD_EXCLUSIVE directives
which do not match this kernel/arch/config for any modules.
This indicates that it should not be built.

Autoinstall on ${KERNEL_VER} succeeded for module(s) dkms_dependencies_test dkms_noisy_test dkms_patches_test dkms_scripts_test dkms_test.
Autoinstall on ${KERNEL_VER} was skipped for module(s) dkms_build_exclusive_test.
EOF
run_status_with_expected_output 'dkms_patches_test' << EOF
dkms_patches_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
run_status_with_expected_output 'dkms_scripts_test' << EOF
dkms_scripts_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
run_status_with_expected_output 'dkms_noisy_test' << EOF
dkms_noisy_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
run_status_with_expected_output 'dkms_dependencies_test' << EOF
dkms_dependencies_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
run_status_with_expected_output 'dkms_build_exclusive_test' << EOF
dkms_build_exclusive_test/1.0: added
EOF
run_status_with_expected_output 'dkms_noautoinstall_test' << EOF
dkms_noautoinstall_test/1.0: added
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Testing dkms match (same kernel error)'
run_with_expected_error 2 dkms match --templatekernel="${KERNEL_VER}" -k "${KERNEL_VER}" << EOF

Error! The templatekernel and the specified kernel version are the same.
EOF

echo 'Testing dkms match with a specific module (nothing to match on fake template)'
run_with_expected_output dkms match --templatekernel=fake_kernel -k "${KERNEL_VER}" -m dkms_test << EOF

Matching modules in kernel: ${KERNEL_VER} (${KERNEL_ARCH})
to the configuration of kernel: fake_kernel (${KERNEL_ARCH})

There is nothing to be done for this match.
EOF

echo 'Testing dkms match without module (nothing to match on fake template)'
run_with_expected_output dkms match --templatekernel=fake_kernel -k "${KERNEL_VER}" << EOF

Matching modules in kernel: ${KERNEL_VER} (${KERNEL_ARCH})
to the configuration of kernel: fake_kernel (${KERNEL_ARCH})

There is nothing to be done for this match.
EOF

echo 'Running dkms kernel_prerm'
run_with_expected_output dkms kernel_prerm -k "${KERNEL_VER}" << EOF
dkms: removing module dkms_dependencies_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Module dkms_dependencies_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_dependencies_test.ko${mod_compression_ext}

dkms: removing module dkms_noisy_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Module dkms_noisy_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_noisy_test.ko${mod_compression_ext}
Running the post_remove script:
/var/lib/dkms/dkms_noisy_test/1.0/source/script.sh post_remove
post_remove: line 1
post_remove: line 2/stderr
post_remove: line 3
post_remove: line 4/stderr
post_remove: line 5

dkms: removing module dkms_patches_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Module dkms_patches_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_patches_test.ko${mod_compression_ext}

dkms: removing module dkms_scripts_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Module dkms_scripts_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_scripts_test.ko${mod_compression_ext}
Running the post_remove script:

dkms: removing module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}

Running depmod... done.
EOF
run_status_with_expected_output 'dkms_patches_test' << EOF
dkms_patches_test/1.0: added
EOF
run_status_with_expected_output 'dkms_scripts_test' << EOF
dkms_scripts_test/1.0: added
EOF
run_status_with_expected_output 'dkms_noisy_test' << EOF
dkms_noisy_test/1.0: added
EOF
run_status_with_expected_output 'dkms_dependencies_test' << EOF
dkms_dependencies_test/1.0: added
EOF
run_status_with_expected_output 'dkms_build_exclusive_test' << EOF
dkms_build_exclusive_test/1.0: added
EOF
run_status_with_expected_output 'dkms_noautoinstall_test' << EOF
dkms_noautoinstall_test/1.0: added
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

echo 'Running dkms kernel_prerm again'
run_with_expected_output dkms kernel_prerm -k "${KERNEL_VER}" << EOF
EOF
run_status_with_expected_output 'dkms_patches_test' << EOF
dkms_patches_test/1.0: added
EOF
run_status_with_expected_output 'dkms_scripts_test' << EOF
dkms_scripts_test/1.0: added
EOF
run_status_with_expected_output 'dkms_noisy_test' << EOF
dkms_noisy_test/1.0: added
EOF
run_status_with_expected_output 'dkms_dependencies_test' << EOF
dkms_dependencies_test/1.0: added
EOF
run_status_with_expected_output 'dkms_build_exclusive_test' << EOF
dkms_build_exclusive_test/1.0: added
EOF
run_status_with_expected_output 'dkms_noautoinstall_test' << EOF
dkms_noautoinstall_test/1.0: added
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

echo 'Removing the test module with patches'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_patches_test -v 1.0 << EOF
Module dkms_patches_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
Module dkms_patches_test/1.0 is not built for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_patches_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_patches_test' << EOF
EOF

echo 'Removing the test module with pre/post scripts'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_scripts_test -v 1.0 << EOF
Module dkms_scripts_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
Module dkms_scripts_test/1.0 is not built for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_scripts_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_scripts_test' << EOF
EOF

echo 'Removing the noisy test module'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_noisy_test -v 1.0 << EOF
Module dkms_noisy_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
Module dkms_noisy_test/1.0 is not built for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_noisy_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_noisy_test' << EOF
EOF

echo 'Removing the test module with dependencies'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_dependencies_test -v 1.0 << EOF
Module dkms_dependencies_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
Module dkms_dependencies_test/1.0 is not built for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_dependencies_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_dependencies_test' << EOF
EOF

echo 'Removing the build-exclusive test module'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_build_exclusive_test -v 1.0 << EOF
Module dkms_build_exclusive_test/1.0 is not built for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_build_exclusive_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_build_exclusive_test' << EOF
EOF

echo 'Removing the noautoinstall test module'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_noautoinstall_test -v 1.0 << EOF
Module dkms_noautoinstall_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
Module dkms_noautoinstall_test/1.0 is not built for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_noautoinstall_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_noautoinstall_test' << EOF
EOF

echo 'Removing the test module'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
Module dkms_test/1.0 is not built for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF

remove_module_source_tree \
        /usr/src/dkms_patches_test-1.0 \
        /usr/src/dkms_scripts_test-1.0 \
        /usr/src/dkms_noisy_test-1.0 \
        /usr/src/dkms_dependencies_test-1.0 \
        /usr/src/dkms_build_exclusive_test-1.0 \
        /usr/src/dkms_noautoinstall_test-1.0 \
        /usr/src/dkms_test-1.0

echo 'Checking that the environment is clean again'
check_no_dkms_test

fi  # multiple tests

if [[ ! $only || $only = malformed ]]; then

############################################################################
echo '*** Testing malformed/borderline dkms.conf'
############################################################################

abspwd=$(readlink -f "$(pwd)")

echo 'Testing dkms add of source tree without dkms.conf (expected error)'
run_with_expected_error 1 dkms add "${abspwd}/test/dkms_conf_test_no_conf" << EOF

Error! Arguments <module> and <module-version> are not specified.
Usage: add <module>/<module-version> or
       add -m <module>/<module-version> or
       add -m <module> -v <module-version>
EOF

echo 'Testing dkms add with empty dkms.conf (expected error)'
run_with_expected_error 8 dkms add test/dkms_conf_test_empty << EOF
dkms.conf: Error! No 'PACKAGE_NAME' directive specified.
dkms.conf: Error! No 'PACKAGE_VERSION' directive specified.
Errors were encountered when processing ${abspwd}/test/dkms_conf_test_empty/dkms.conf

Error! Bad conf file.
File: ${abspwd}/test/dkms_conf_test_empty/dkms.conf does not represent a valid dkms.conf file.
EOF

echo 'Testing dkms add with a name or a version that cannot be a directory (expected error)'
BAD_NAME_DIR=$(mktemp -d)
for name in . .. ../dkms_test 'dkms test' dkms{/,:,\,,%,\&,\;,\|,\<,\>,\(,\),\[,\],\{,\},\*,\?,\\,\',\",\$,\`}test; do
    printf 'PACKAGE_NAME=%q\nPACKAGE_VERSION=1.0\n' "${name}" > "${BAD_NAME_DIR}/dkms.conf"
    cat > "${BAD_NAME_DIR}/expected" << EOF

Error! Invalid name or version of a module: '${name}'
It cannot be '.' or '..', or contain whitespace or any of / : , % & ; | < > ( ) [ ] { } * ? \\ ' " \$ \`
EOF
    # These are evaluated in dkms.conf, and do not end up in the name
    if [[ ${name} != *[\"\$\`]* ]]; then
        run_with_expected_error 1 dkms add "${BAD_NAME_DIR}" < "${BAD_NAME_DIR}/expected"
    else
        run_with_expected_error 1 dkms add -m "${name}" -v 1.0 < "${BAD_NAME_DIR}/expected"
    fi
    run_with_expected_error 1 dkms add -m dkms_test -v "${name}" < "${BAD_NAME_DIR}/expected"
done
rm -r "${BAD_NAME_DIR}"
run_status_with_expected_output 'dkms_test' << EOF
EOF

echo 'Testing dkms.conf with invalid values (expected error)'
run_with_expected_error 8 dkms add test/dkms_conf_test_invalid << EOF
dkms.conf: Error! No 'BUILT_MODULE_NAME' directive specified for record #0.
dkms.conf: Error! 'DEST_MODULE_NAME' directive ends in '.o' or '.ko' in record #0.
dkms.conf: Error! Directive 'DEST_MODULE_LOCATION' does not begin with
'/kernel', '/updates', or '/extra' in record #0.
dkms.conf: Error! 'BUILT_MODULE_NAME' directive ends in '.o' or '.ko' in record #1.
dkms.conf: Error! No 'DEST_MODULE_LOCATION' directive specified for record #1.
dkms.conf: Error! Unsupported AUTOINSTALL value 'maybe'
Errors were encountered when processing ${abspwd}/test/dkms_conf_test_invalid/dkms.conf

Error! Bad conf file.
File: ${abspwd}/test/dkms_conf_test_invalid/dkms.conf does not represent a valid dkms.conf file.
EOF

# --------------------------------------------------------------------------

echo 'Testing the reported config path when no explicit path is supplied'
invalid_conf_tree="${tmpdir}/dkms-invalid-default"
invalid_conf_registration="$invalid_conf_tree/dkms_conf_test/1.0"
invalid_conf_path="$invalid_conf_registration/source/dkms.conf"
invalid_conf_fixture="${abspwd}/test/dkms_conf_test_empty"
mkdir -p "$invalid_conf_registration"
ln -s "$invalid_conf_fixture" "$invalid_conf_registration/source"

run_with_expected_error 8 dkms build --dkmstree "$invalid_conf_tree" \
    -k "${KERNEL_VER}" -m dkms_conf_test -v 1.0 << EOF
dkms.conf: Error! No 'PACKAGE_NAME' directive specified.
dkms.conf: Error! No 'PACKAGE_VERSION' directive specified.
Errors were encountered when processing ${invalid_conf_fixture}/dkms.conf

Error! Bad conf file.
File: ${invalid_conf_path} does not represent a valid dkms.conf file.
EOF

# Mark the test entry installed to exercise the non-strict uninstall read.
invalid_conf_build="$invalid_conf_registration/${KERNEL_VER}/${KERNEL_ARCH}"
mkdir -p "$invalid_conf_build/module"
ln -s "$invalid_conf_build" "$invalid_conf_tree/dkms_conf_test/kernel-${KERNEL_VER}-${KERNEL_ARCH}"
run_with_expected_error 8 dkms uninstall --dkmstree "$invalid_conf_tree" \
    -k "${KERNEL_VER}" -m dkms_conf_test -v 1.0 << EOF
Module dkms_conf_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
dkms.conf: Error! No 'PACKAGE_NAME' directive specified.
dkms.conf: Error! No 'PACKAGE_VERSION' directive specified.
Errors were encountered when processing ${invalid_conf_fixture}/dkms.conf

Error! Bad conf file.
File: ${invalid_conf_path} does not represent a valid dkms.conf file.
EOF

# --------------------------------------------------------------------------

echo 'Testing dkms.conf defining zero modules'
run_with_expected_output dkms add test/dkms_conf_test_zero_modules << EOF
dkms.conf: Warning! Zero modules specified.
Creating symlink /var/lib/dkms/dkms_conf_test/1.0/source -> /usr/src/dkms_conf_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_conf_test-1.0
run_status_with_expected_output 'dkms_conf_test' << EOF
dkms_conf_test/1.0: added
EOF

run_with_expected_output dkms remove --all -m dkms_conf_test -v 1.0 << EOF
Deleting module dkms_conf_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_conf_test' << EOF
EOF

echo 'Testing add/build/install of a test module building zero kernel modules'
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_conf_test -v 1.0 << EOF
dkms.conf: Warning! Zero modules specified.
Creating symlink /var/lib/dkms/dkms_conf_test/1.0/source -> /usr/src/dkms_conf_test-1.0

dkms.conf: Warning! Zero modules specified.
${SIGNING_PROLOGUE}
Building module(s)... done.
dkms.conf: Warning! Zero modules specified.
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_conf_test' << EOF
dkms_conf_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

run_with_expected_output dkms remove --all -m dkms_conf_test -v 1.0 << EOF
Module dkms_conf_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Running depmod... done.

Deleting module dkms_conf_test/1.0 completely from the DKMS tree.
EOF

remove_module_source_tree /usr/src/dkms_conf_test-1.0

# --------------------------------------------------------------------------

echo 'Testing dkms.conf with defaulted BUILT_MODULE_NAME'
run_with_expected_output dkms add test/dkms_conf_test_defaulted_BUILT_MODULE_NAME << EOF
Creating symlink /var/lib/dkms/dkms_conf_test/1.0/source -> /usr/src/dkms_conf_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_conf_test-1.0
run_status_with_expected_output 'dkms_conf_test' << EOF
dkms_conf_test/1.0: added
EOF

echo 'Building test module without source (expected error)'
run_with_expected_error 8 dkms build -k "${KERNEL_VER}" -m dkms_conf_test -v 1.0 << EOF

Error! The directory /var/lib/dkms/dkms_conf_test/1.0/source does not appear to have module source located within it.
Build halted.
EOF
run_status_with_expected_output 'dkms_conf_test' << EOF
dkms_conf_test/1.0: added
EOF

run_with_expected_output dkms remove --all -m dkms_conf_test -v 1.0 << EOF
Deleting module dkms_conf_test/1.0 completely from the DKMS tree.
EOF

remove_module_source_tree /usr/src/dkms_conf_test-1.0

# --------------------------------------------------------------------------

echo 'Testing dkms.conf with sparse BUILT_MODULE_NAME[] array (expected error)'
run_with_expected_error 8 dkms add test/dkms_conf_test_sparse_arrays << EOF
dkms.conf: Error! No 'BUILT_MODULE_NAME' directive specified for record #0.
dkms.conf: Error! No 'DEST_MODULE_LOCATION' directive specified for record #0.
dkms.conf: Error! No 'BUILT_MODULE_NAME' directive specified for record #2.
dkms.conf: Error! No 'DEST_MODULE_LOCATION' directive specified for record #2.
dkms.conf: Error! No 'BUILT_MODULE_NAME' directive specified for record #4.
dkms.conf: Error! Directive 'DEST_MODULE_LOCATION' does not begin with
'/kernel', '/updates', or '/extra' in record #4.
Errors were encountered when processing ${abspwd}/test/dkms_conf_test_sparse_arrays/dkms.conf

Error! Bad conf file.
File: ${abspwd}/test/dkms_conf_test_sparse_arrays/dkms.conf does not represent a valid dkms.conf file.
EOF

# --------------------------------------------------------------------------

echo 'Testing dkms.conf with missing patch'
run_with_expected_output dkms add test/dkms_conf_test_patch_missing << EOF
Creating symlink /var/lib/dkms/dkms_conf_test/1.0/source -> /usr/src/dkms_conf_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_conf_test-1.0
run_status_with_expected_output 'dkms_conf_test' << EOF
dkms_conf_test/1.0: added
EOF

echo ' Building test module with missing patch (expected error)'
run_with_expected_error 5 dkms build -k "${KERNEL_VER}" -m dkms_conf_test -v 1.0 << EOF
${SIGNING_PROLOGUE}

Error! Patch missing.patch as specified in dkms.conf cannot be
found in /var/lib/dkms/dkms_conf_test/1.0/build/patches/.
EOF
run_status_with_expected_output 'dkms_conf_test' << EOF
dkms_conf_test/1.0: added
EOF

run_with_expected_output dkms remove --all -m dkms_conf_test -v 1.0 << EOF
Deleting module dkms_conf_test/1.0 completely from the DKMS tree.
EOF

remove_module_source_tree /usr/src/dkms_conf_test-1.0

# --------------------------------------------------------------------------

echo 'Testing dkms.conf with bad patch path (../some.patch)'
run_with_expected_output dkms add test/dkms_conf_test_patch_badpath1 << EOF
Creating symlink /var/lib/dkms/dkms_conf_test/1.0/source -> /usr/src/dkms_conf_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_conf_test-1.0
run_status_with_expected_output 'dkms_conf_test' << EOF
dkms_conf_test/1.0: added
EOF

echo ' Building test module with bad patch path (expected error)'
run_with_expected_error 5 dkms build -k "${KERNEL_VER}" -m dkms_conf_test -v 1.0 << EOF
${SIGNING_PROLOGUE}

Error! Patch ../badpath.patch as specified in dkms.conf contains '..' path component.
EOF
run_status_with_expected_output 'dkms_conf_test' << EOF
dkms_conf_test/1.0: added
EOF

run_with_expected_output dkms remove --all -m dkms_conf_test -v 1.0 << EOF
Deleting module dkms_conf_test/1.0 completely from the DKMS tree.
EOF

remove_module_source_tree /usr/src/dkms_conf_test-1.0

# --------------------------------------------------------------------------

echo 'Testing dkms.conf with bad patch path (path/../some.patch)'
run_with_expected_output dkms add test/dkms_conf_test_patch_badpath2 << EOF
Creating symlink /var/lib/dkms/dkms_conf_test/1.0/source -> /usr/src/dkms_conf_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_conf_test-1.0
run_status_with_expected_output 'dkms_conf_test' << EOF
dkms_conf_test/1.0: added
EOF

echo ' Building test module with bad patch path (expected error)'
run_with_expected_error 5 dkms build -k "${KERNEL_VER}" -m dkms_conf_test -v 1.0 << EOF
${SIGNING_PROLOGUE}

Error! Patch subdir/../badpath.patch as specified in dkms.conf contains '..' path component.
EOF
run_status_with_expected_output 'dkms_conf_test' << EOF
dkms_conf_test/1.0: added
EOF

run_with_expected_output dkms remove --all -m dkms_conf_test -v 1.0 << EOF
Deleting module dkms_conf_test/1.0 completely from the DKMS tree.
EOF

remove_module_source_tree /usr/src/dkms_conf_test-1.0

# --------------------------------------------------------------------------

echo 'Testing dkms.conf specifying a module twice (expected error)'
run_with_expected_error 8 dkms add test/dkms_duplicate_test << EOF
dkms.conf: Error! Duplicate module 'dkms_duplicate_test' in 'BUILT_MODULE_NAME[1]'.
dkms.conf: Error! Duplicate module 'dkms_duplicate_test' in 'DEST_MODULE_NAME[1]'.

Error! Bad conf file.
File: /usr/src/dkms_duplicate_test-1.0/dkms.conf does not represent a valid dkms.conf file.
EOF
check_module_source_tree_created /usr/src/dkms_duplicate_test-1.0
run_status_with_expected_output 'dkms_duplicate_test' << EOF
EOF

remove_module_source_tree /usr/src/dkms_duplicate_test-1.0

# --------------------------------------------------------------------------

echo 'Testing dkms.conf specifying a module twice in BUILT_MODULE_NAME[] (expected error)'
run_with_expected_error 8 dkms add test/dkms_duplicate_built_test-1.0 << EOF
dkms.conf: Error! Duplicate module 'dkms_duplicate_built_test' in 'BUILT_MODULE_NAME[1]'.

Error! Bad conf file.
File: /usr/src/dkms_duplicate_built_test-1.0/dkms.conf does not represent a valid dkms.conf file.
EOF
check_module_source_tree_created /usr/src/dkms_duplicate_built_test-1.0
run_status_with_expected_output 'dkms_duplicate_built_test' << EOF
EOF

remove_module_source_tree /usr/src/dkms_duplicate_built_test-1.0

# --------------------------------------------------------------------------

echo 'Testing dkms.conf specifying a module twice in DEST_MODULE_NAME[] (expected error)'
run_with_expected_error 8 dkms add test/dkms_duplicate_dest_test-1.0 << EOF
dkms.conf: Error! Duplicate module 'dkms_duplicate_dest_test' in 'DEST_MODULE_NAME[1]'.

Error! Bad conf file.
File: /usr/src/dkms_duplicate_dest_test-1.0/dkms.conf does not represent a valid dkms.conf file.
EOF
check_module_source_tree_created /usr/src/dkms_duplicate_dest_test-1.0
run_status_with_expected_output 'dkms_duplicate_dest_test' << EOF
EOF

remove_module_source_tree /usr/src/dkms_duplicate_dest_test-1.0

# --------------------------------------------------------------------------

echo 'Testing dkms.conf with CR/LF line endings'
run_with_expected_output dkms add test/dkms_crlf_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_crlf_test/1.0/source -> /usr/src/dkms_crlf_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_crlf_test-1.0
run_status_with_expected_output 'dkms_crlf_test' << EOF
dkms_crlf_test/1.0: added
EOF

echo ' Building and installing the test module'
set_signing_message "dkms_crlf_test" "1.0" "dkms_dos_test"
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_crlf_test -v 1.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_dos_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_crlf_test' << EOF
dkms_crlf_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo ' Removing the test module'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_crlf_test -v 1.0 << EOF
Module dkms_crlf_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_dos_test.ko${mod_compression_ext}
Running depmod... done.

Deleting module dkms_crlf_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_crlf_test' << EOF
EOF

remove_module_source_tree /usr/src/dkms_crlf_test-1.0

# --------------------------------------------------------------------------

echo 'Testing dkms.conf with deprecated directives'
run_with_expected_output dkms add test/dkms_deprecated_test-1.0 << EOF
Deprecated feature: CLEAN (/usr/src/dkms_deprecated_test-1.0/dkms.conf)
Deprecated feature: REMAKE_INITRD (/usr/src/dkms_deprecated_test-1.0/dkms.conf)
Deprecated feature: OBSOLETE_BY (/usr/src/dkms_deprecated_test-1.0/dkms.conf): use BUILD_EXCLUSIVE_KERNEL_MAX instead
Creating symlink /var/lib/dkms/dkms_deprecated_test/1.0/source -> /usr/src/dkms_deprecated_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_deprecated_test-1.0
run_status_with_expected_output 'dkms_deprecated_test' << EOF
dkms_deprecated_test/1.0: added
EOF

echo ' Building and installing the test module'
set_signing_message "dkms_deprecated_test" "1.0"
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_deprecated_test -v 1.0 << EOF
Deprecated feature: CLEAN (/var/lib/dkms/dkms_deprecated_test/1.0/source/dkms.conf)
Deprecated feature: REMAKE_INITRD (/var/lib/dkms/dkms_deprecated_test/1.0/source/dkms.conf)
Deprecated feature: OBSOLETE_BY (/var/lib/dkms/dkms_deprecated_test/1.0/source/dkms.conf): use BUILD_EXCLUSIVE_KERNEL_MAX instead
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_deprecated_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_deprecated_test' << EOF
dkms_deprecated_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo ' Removing the test module'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_deprecated_test -v 1.0 << EOF
Module dkms_deprecated_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_deprecated_test.ko${mod_compression_ext}
Running depmod... done.

Deleting module dkms_deprecated_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_deprecated_test' << EOF
EOF

remove_module_source_tree /usr/src/dkms_deprecated_test-1.0

# --------------------------------------------------------------------------

echo 'Checking that the environment is clean again'
check_no_dkms_test

fi  # malformed tests

if [[ ! $only || $only = multiversion ]]; then

############################################################################
echo '*** Testing dkms on a module with multiple versions'
############################################################################

echo 'Adding the multiver test modules by directory'
run_with_expected_output dkms add test/dkms_multiver_test/1.0 << EOF
Creating symlink /var/lib/dkms/dkms_multiver_test/1.0/source -> /usr/src/dkms_multiver_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_multiver_test-1.0
run_status_with_expected_output 'dkms_multiver_test' << EOF
dkms_multiver_test/1.0: added
EOF
run_with_expected_output dkms add test/dkms_multiver_test/2.0 << EOF
Creating symlink /var/lib/dkms/dkms_multiver_test/2.0/source -> /usr/src/dkms_multiver_test-2.0
EOF
check_module_source_tree_created /usr/src/dkms_multiver_test-2.0
run_status_with_expected_output 'dkms_multiver_test' << EOF
dkms_multiver_test/1.0: added
dkms_multiver_test/2.0: added
EOF

echo 'Building the multiver test modules'
set_signing_message "dkms_multiver_test" "1.0"
run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_multiver_test -v 1.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
EOF
run_status_with_expected_output 'dkms_multiver_test' << EOF
dkms_multiver_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
dkms_multiver_test/2.0: added
EOF
set_signing_message "dkms_multiver_test" "2.0"
run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_multiver_test -v 2.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
EOF
run_status_with_expected_output 'dkms_multiver_test' << EOF
dkms_multiver_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
dkms_multiver_test/2.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF

echo 'Installing the multiver test modules'
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_multiver_test -v 1.0 << EOF
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_multiver_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_multiver_test' << EOF
dkms_multiver_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
dkms_multiver_test/2.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF
# Nothing is changed if dkms cannot note down that depmod has to run
create_failing_command touch '*/depmod-pending-*'
PATH="${tmpdir}:${PATH}" run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_multiver_test -v 2.0 << EOF
Module dkms_multiver_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
touch: simulated error

Error! Cannot write to /var/lib/dkms

Error! Failed to uninstall dkms_multiver_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}).
EOF
rm "${tmpdir}/touch"
run_status_with_expected_output 'dkms_multiver_test' << EOF
dkms_multiver_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
dkms_multiver_test/2.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF
# If the upgrade is interrupted when the old version is gone, depmod still has to run
active_link="/var/lib/dkms/dkms_multiver_test/kernel-${KERNEL_VER}-${KERNEL_ARCH}"
create_failing_command mkdir '*/original_module/*' \
    "[ ! -L ${active_link} ] || exec $(command -v mkdir) \"\$@\"; kill -KILL \$PPID; exit 1"
if PATH="${tmpdir}:${PATH}" dkms install -k "${KERNEL_VER}" -m dkms_multiver_test -v 2.0 > /dev/null 2>&1; then
    echo >&2 'Error: the upgrade was not interrupted'
    exit 1
fi
rm "${tmpdir}/mkdir"
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_multiver_test -v 2.0 << EOF
Running depmod... done.
Module dkms_multiver_test/2.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
EOF
if grep -q dkms_multiver_test "/lib/modules/${KERNEL_VER}/modules.dep"; then
    echo >&2 'Error: depmod did not run after the upgrade was interrupted'
    exit 1
fi
dkms install -k "${KERNEL_VER}" -m dkms_multiver_test -v 1.0 > /dev/null
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_multiver_test -v 2.0 << EOF
Module dkms_multiver_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_multiver_test.ko${mod_compression_ext}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_multiver_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_multiver_test' << EOF
dkms_multiver_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
dkms_multiver_test/2.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_multiver_test -v 1.0 << EOF

Error! Module version 1.0 for dkms_multiver_test.ko${mod_compression_ext}
is not newer than what is already found in kernel ${KERNEL_VER} (2.0).
You may override by specifying --force.

Error! Installation aborted.
EOF
run_status_with_expected_output 'dkms_multiver_test' << EOF
dkms_multiver_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
dkms_multiver_test/2.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Uninstalling the multiver test modules'
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_multiver_test -v 1.0 << EOF
Module dkms_multiver_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
EOF
run_status_with_expected_output 'dkms_multiver_test' << EOF
dkms_multiver_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
dkms_multiver_test/2.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_multiver_test -v 2.0 << EOF
Module dkms_multiver_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_multiver_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_multiver_test' << EOF
dkms_multiver_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
dkms_multiver_test/2.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF
if [[ -e "/lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_multiver_test.ko${mod_compression_ext}" ]] ; then
    echo >&2 "Error: module not removed in /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_multiver_test.ko${mod_compression_ext}"
    exit 1
fi

echo 'Unbuilding the multiver test modules'
run_with_expected_output dkms unbuild -k "${KERNEL_VER}" -m dkms_multiver_test -v 1.0 << EOF
Module dkms_multiver_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
EOF
run_status_with_expected_output 'dkms_multiver_test' << EOF
dkms_multiver_test/1.0: added
dkms_multiver_test/2.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF
run_with_expected_output dkms unbuild -k "${KERNEL_VER}" -m dkms_multiver_test -v 2.0 << EOF
Module dkms_multiver_test/2.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
EOF
run_status_with_expected_output 'dkms_multiver_test' << EOF
dkms_multiver_test/1.0: added
dkms_multiver_test/2.0: added
EOF

echo 'Removing the multiver test modules'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_multiver_test -v 1.0 << EOF
Module dkms_multiver_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
Module dkms_multiver_test/1.0 is not built for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_multiver_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_multiver_test' << EOF
dkms_multiver_test/2.0: added
EOF
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_multiver_test -v 2.0 << EOF
Module dkms_multiver_test/2.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
Module dkms_multiver_test/2.0 is not built for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_multiver_test/2.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_multiver_test' << EOF
EOF

remove_module_source_tree /usr/src/dkms_multiver_test-1.0 /usr/src/dkms_multiver_test-2.0

echo 'Checking that the environment is clean again'
check_no_dkms_test

############################################################################
echo '*** Testing dkms on a module whose kernel module is renamed between versions'
############################################################################

echo 'Adding the rename test modules by directory'
run_with_expected_output dkms add test/dkms_rename_test/1.0 << EOF
Creating symlink /var/lib/dkms/dkms_rename_test/1.0/source -> /usr/src/dkms_rename_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_rename_test-1.0
run_with_expected_output dkms add test/dkms_rename_test/2.0 << EOF
Creating symlink /var/lib/dkms/dkms_rename_test/2.0/source -> /usr/src/dkms_rename_test-2.0
EOF
check_module_source_tree_created /usr/src/dkms_rename_test-2.0
run_status_with_expected_output 'dkms_rename_test' << EOF
dkms_rename_test/1.0: added
dkms_rename_test/2.0: added
EOF

echo 'Installing the rename test module 1.0'
set_signing_message "dkms_rename_test" "1.0" "dkms_rename_test_v1"
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_rename_test -v 1.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_rename_test_v1.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_rename_test' << EOF
dkms_rename_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
dkms_rename_test/2.0: added
EOF
check_installed_module_present dkms_rename_test_v1

echo 'Installing the rename test module 2.0, the 1.0 module must be uninstalled'
set_signing_message "dkms_rename_test" "2.0" "dkms_rename_test_v2"
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_rename_test -v 2.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
Module dkms_rename_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_rename_test_v1.ko${mod_compression_ext}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_rename_test_v2.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_rename_test' << EOF
dkms_rename_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
dkms_rename_test/2.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
check_installed_module_absent dkms_rename_test_v1
check_installed_module_present dkms_rename_test_v2

echo 'Installing the rename test module 1.0 again, the 2.0 module must be uninstalled'
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_rename_test -v 1.0 << EOF
Module dkms_rename_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_rename_test_v2.ko${mod_compression_ext}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_rename_test_v1.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_rename_test' << EOF
dkms_rename_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
dkms_rename_test/2.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF
check_installed_module_present dkms_rename_test_v1
check_installed_module_absent dkms_rename_test_v2

echo 'Removing the rename test modules'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_rename_test -v 1.0 << EOF
Module dkms_rename_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_rename_test_v1.ko${mod_compression_ext}
Running depmod... done.

Deleting module dkms_rename_test/1.0 completely from the DKMS tree.
EOF
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_rename_test -v 2.0 << EOF
Module dkms_rename_test/2.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_rename_test/2.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_rename_test' << EOF
EOF
check_installed_module_absent dkms_rename_test_v1
check_installed_module_absent dkms_rename_test_v2

remove_module_source_tree /usr/src/dkms_rename_test-1.0 /usr/src/dkms_rename_test-2.0

echo 'Checking that the environment is clean again'
check_no_dkms_test

fi  # multiversion tests

if [[ ! $only || $only = noversion ]]; then

############################################################################
echo '*** Testing dkms operations on modules with no or empty version'
############################################################################

echo 'Adding the nover/emptyver test modules by directory'
run_with_expected_output dkms add test/dkms_nover_test << EOF
Creating symlink /var/lib/dkms/dkms_nover_test/1.0/source -> /usr/src/dkms_nover_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_nover_test-1.0
run_status_with_expected_output 'dkms_nover_test' << EOF
dkms_nover_test/1.0: added
EOF
run_with_expected_output dkms add test/dkms_emptyver_test << EOF
Creating symlink /var/lib/dkms/dkms_emptyver_test/1.0/source -> /usr/src/dkms_emptyver_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_emptyver_test-1.0
run_status_with_expected_output 'dkms_emptyver_test' << EOF
dkms_emptyver_test/1.0: added
EOF

echo 'Building the nover/emptyver test modules'
set_signing_message "dkms_nover_test" "1.0"
run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_nover_test -v 1.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
EOF
run_status_with_expected_output 'dkms_nover_test' << EOF
dkms_nover_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF
set_signing_message "dkms_emptyver_test" "1.0"
run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_emptyver_test -v 1.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
EOF
run_status_with_expected_output 'dkms_emptyver_test' << EOF
dkms_emptyver_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF

echo 'Installing the nover/emptyver test modules'
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_nover_test -v 1.0 << EOF
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_nover_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_nover_test' << EOF
dkms_nover_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_emptyver_test -v 1.0 << EOF
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_emptyver_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_emptyver_test' << EOF
dkms_emptyver_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Uninstalling the nover/emptyver test modules'
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_nover_test -v 1.0 << EOF
Module dkms_nover_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_nover_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_nover_test' << EOF
dkms_nover_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF
if [[ -e "/lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_nover_test.ko${mod_compression_ext}" ]] ; then
    echo >&2 "Error: module not removed in /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_nover_test.ko${mod_compression_ext}"
    exit 1
fi
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_emptyver_test -v 1.0 << EOF
Module dkms_emptyver_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_emptyver_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_emptyver_test' << EOF
dkms_emptyver_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF
if [[ -e "/lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_emptyver_test.ko${mod_compression_ext}" ]] ; then
    echo >&2 "Error: module not removed in /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_emptyver_test.ko${mod_compression_ext}"
    exit 1
fi

echo 'Unbuilding the nover/emptyver test modules'
run_with_expected_output dkms unbuild -k "${KERNEL_VER}" -m dkms_nover_test -v 1.0 << EOF
Module dkms_nover_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
EOF
run_status_with_expected_output 'dkms_nover_test' << EOF
dkms_nover_test/1.0: added
EOF
run_with_expected_output dkms unbuild -k "${KERNEL_VER}" -m dkms_emptyver_test -v 1.0 << EOF
Module dkms_emptyver_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
EOF
run_status_with_expected_output 'dkms_emptyver_test' << EOF
dkms_emptyver_test/1.0: added
EOF

echo 'Removing the nover/emptyver test modules'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_nover_test -v 1.0 << EOF
Module dkms_nover_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
Module dkms_nover_test/1.0 is not built for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_nover_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_nover_test' << EOF
EOF
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_emptyver_test -v 1.0 << EOF
Module dkms_emptyver_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
Module dkms_emptyver_test/1.0 is not built for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_emptyver_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_emptyver_test' << EOF
EOF

remove_module_source_tree /usr/src/dkms_nover_test-1.0 /usr/src/dkms_emptyver_test-1.0

echo 'Adding the nover update test modules 1.0 by directory'
run_with_expected_output dkms add test/dkms_nover_update_test/1.0 << EOF
Creating symlink /var/lib/dkms/dkms_nover_update_test/1.0/source -> /usr/src/dkms_nover_update_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_nover_update_test-1.0
run_status_with_expected_output 'dkms_nover_update_test' << EOF
dkms_nover_update_test/1.0: added
EOF

echo 'Installing the nover update test 1.0 modules'
set_signing_message "dkms_nover_update_test" "1.0"
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_nover_update_test -v 1.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_nover_update_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_nover_update_test' << EOF
dkms_nover_update_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Adding the nover update test modules 2.0 by directory'
run_with_expected_output dkms add test/dkms_nover_update_test/2.0 << EOF
Creating symlink /var/lib/dkms/dkms_nover_update_test/2.0/source -> /usr/src/dkms_nover_update_test-2.0
EOF
check_module_source_tree_created /usr/src/dkms_nover_update_test-2.0
run_status_with_expected_output 'dkms_nover_update_test' << EOF
dkms_nover_update_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
dkms_nover_update_test/2.0: added
EOF

echo 'Installing the nover update test 2.0 modules'
set_signing_message "dkms_nover_update_test" "2.0"
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_nover_update_test -v 2.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
Module dkms_nover_update_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_nover_update_test.ko${mod_compression_ext}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_nover_update_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_nover_update_test' << EOF
dkms_nover_update_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
dkms_nover_update_test/2.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Adding the nover update test modules 3.0 by directory'
run_with_expected_output dkms add test/dkms_nover_update_test/3.0 << EOF
Creating symlink /var/lib/dkms/dkms_nover_update_test/3.0/source -> /usr/src/dkms_nover_update_test-3.0
EOF
check_module_source_tree_created /usr/src/dkms_nover_update_test-3.0
run_status_with_expected_output 'dkms_nover_update_test' << EOF
dkms_nover_update_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
dkms_nover_update_test/2.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
dkms_nover_update_test/3.0: added
EOF

echo 'Building the nover update test 3.0 modules'
set_signing_message "dkms_nover_update_test" "3.0"
run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_nover_update_test -v 3.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
EOF
run_status_with_expected_output 'dkms_nover_update_test' << EOF
dkms_nover_update_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
dkms_nover_update_test/2.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
dkms_nover_update_test/3.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF

MODULE_PATH_2="/var/lib/dkms/dkms_nover_update_test/2.0/${KERNEL_VER}/${KERNEL_ARCH}/module/dkms_nover_update_test.ko${mod_compression_ext}"
MODULE_PATH_3="/var/lib/dkms/dkms_nover_update_test/3.0/${KERNEL_VER}/${KERNEL_ARCH}/module/dkms_nover_update_test.ko${mod_compression_ext}"
if ! modinfo "${MODULE_PATH_3}" | grep -q '^srcversion:' && ! diff "${MODULE_PATH_2}" "${MODULE_PATH_3}" &>/dev/null; then
    # On debian, no srcversion in modinfo's output, the installation will always succeed
    echo ' Notice: Skip installation test on this platform'
else
    echo ' Installing the nover update test 3.0 modules (expected error)'
    set_signing_message "dkms_nover_update_test" "3.0"
    run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_nover_update_test -v 3.0 << EOF
Module /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_nover_update_test.ko${mod_compression_ext} already installed (unversioned module), override by specifying --force

Error! Installation aborted.
EOF
    run_status_with_expected_output 'dkms_nover_update_test' << EOF
dkms_nover_update_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
dkms_nover_update_test/2.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
dkms_nover_update_test/3.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF
fi

echo 'Checking ownership of modules without version information'
nover=dkms_nover_update_test
nover_path="/lib/modules/${KERNEL_VER}/${expected_dest_loc}/${nover}.ko${mod_compression_ext}"
first="/var/lib/dkms/${nover}/1.0/${KERNEL_VER}/${KERNEL_ARCH}/module/${nover}.ko${mod_compression_ext}"
if cmp -s "${first}" "${MODULE_PATH_2}"; then
    echo >&2 'Error: the two test modules must differ'
    exit 1
fi
cp "${first}" "${nover_path}"
dkms uninstall -k "${KERNEL_VER}" "${nover}/2.0" > /dev/null
if ! cmp "${first}" "${nover_path}"; then
    echo >&2 'Error: uninstall removed the replacement module'
    exit 1
fi
rm "${nover_path}"

# An unchanged module installed before dkms started keeping records is still ours.
dkms install -k "${KERNEL_VER}" "${nover}/2.0" > /dev/null
rm "${MODULE_PATH_2%/module/*}/.installed_modules"
dkms uninstall -k "${KERNEL_VER}" "${nover}/2.0" > /dev/null
check_installed_module_absent "${nover}"

# A second package can provide a different module with the same name.
other="${nover}_other"
mkdir "${tmpdir}/${other}"
cp -a "test/${nover}/1.0/." "${tmpdir}/${other}/"
sed -i "s/^PACKAGE_NAME=.*/PACKAGE_NAME=${other}/" "${tmpdir}/${other}/dkms.conf"
dkms add "${tmpdir}/${other}" > /dev/null
dkms install -k "${KERNEL_VER}" "${nover}/2.0" > /dev/null
dkms install --force -k "${KERNEL_VER}" "${other}/1.0" > /dev/null
other_path="/var/lib/dkms/${other}/1.0/${KERNEL_VER}/${KERNEL_ARCH}/module/${nover}.ko${mod_compression_ext}"
dkms uninstall -k "${KERNEL_VER}" "${nover}/2.0" > /dev/null
if ! cmp "${other_path}" "${nover_path}"; then
    echo >&2 'Error: the second module was removed'
    exit 1
fi
dkms remove -k "${KERNEL_VER}" "${other}/1.0" > /dev/null
remove_module_source_tree "/usr/src/${other}-1.0"
# Removing the second package can restore the first copy from its archive.
if [[ -f ${nover_path} ]]; then
    cmp "${MODULE_PATH_2}" "${nover_path}"
    rm "${nover_path}"
fi
dkms install -k "${KERNEL_VER}" "${nover}/2.0" > /dev/null

echo 'Removing the nover update test modules'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_nover_update_test -v 3.0 << EOF
Module dkms_nover_update_test/3.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_nover_update_test/3.0 completely from the DKMS tree.
EOF
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_nover_update_test -v 2.0 << EOF
Module dkms_nover_update_test/2.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_nover_update_test.ko${mod_compression_ext}
Running depmod... done.

Deleting module dkms_nover_update_test/2.0 completely from the DKMS tree.
EOF
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_nover_update_test -v 1.0 << EOF
Module dkms_nover_update_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_nover_update_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_nover_update_test' << EOF
EOF

remove_module_source_tree /usr/src/dkms_nover_update_test-{1,2,3}.0

echo 'Checking that the environment is clean'
check_no_dkms_test

fi  # multiversion tests

if [[ ! $only || $only = autoinstall ]]; then

############################################################################
echo '*** Testing dkms autoinstall error handling'
############################################################################

echo 'Adding failing test module by directory'
run_with_expected_output dkms add test/dkms_failing_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_failing_test/1.0/source -> /usr/src/dkms_failing_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_failing_test-1.0

echo 'Adding test module with dependencies on failing test module by directory'
run_with_expected_output dkms add test/dkms_failing_dependencies_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_failing_dependencies_test/1.0/source -> /usr/src/dkms_failing_dependencies_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_failing_dependencies_test-1.0

echo 'Running autoinstall with failing test module and test module with dependencies on the failing module (expected error)'
run_with_expected_error 11 dkms autoinstall -k "${KERNEL_VER}" << EOF
${SIGNING_PROLOGUE}
Autoinstall of module dkms_failing_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Building module(s)...(bad exit status: 2)
Failed command:
make -j1 KERNELRELEASE=${KERNEL_VER} all <omitting possibly set CC/LD/... flags>

Error! Bad return status for module build on kernel: ${KERNEL_VER} (${KERNEL_ARCH})
Consult /var/lib/dkms/dkms_failing_test/1.0/build/make.log for more information.

Autoinstall on ${KERNEL_VER} failed for module(s) dkms_failing_test(10).
dkms_failing_dependencies_test/1.0 autoinstall failed due to missing dependencies: dkms_failing_test.

Error! One or more modules failed to install during autoinstall.
Refer to previous errors for more information.
EOF

echo 'Removing failing test module'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_failing_test -v 1.0 << EOF
Module dkms_failing_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
Module dkms_failing_test/1.0 is not built for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_failing_test/1.0 completely from the DKMS tree.
EOF

remove_module_source_tree /usr/src/dkms_failing_test-1.0

echo 'Removing test module with dependencies'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_failing_dependencies_test -v 1.0 << EOF
Module dkms_failing_dependencies_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
Module dkms_failing_dependencies_test/1.0 is not built for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_failing_dependencies_test/1.0 completely from the DKMS tree.
EOF

remove_module_source_tree /usr/src/dkms_failing_dependencies_test-1.0

# Negative test: BUILD_DEPENDS points to a module that is registered with DKMS
# but won't be installed automatically (AUTOINSTALL=""). Because the dep IS
# known to DKMS, this is a *real* missing-dependency case (not a deferred one)
# and autoinstall must fail with code 11.
echo 'Adding noautoinstall test module (will be the unsatisfiable BUILD_DEPENDS)'
run_with_expected_output dkms add test/dkms_noautoinstall_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_noautoinstall_test/1.0/source -> /usr/src/dkms_noautoinstall_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_noautoinstall_test-1.0

echo 'Adding test module with BUILD_DEPENDS on the noautoinstall module'
run_with_expected_output dkms add test/dkms_dependencies_on_noautoinstall_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_dependencies_on_noautoinstall_test/1.0/source -> /usr/src/dkms_dependencies_on_noautoinstall_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_dependencies_on_noautoinstall_test-1.0

echo 'Running autoinstall with BUILD_DEPENDS on a known-but-not-autoinstalled module (expected error)'
run_with_expected_error 11 dkms autoinstall -k "${KERNEL_VER}" << EOF
dkms_dependencies_on_noautoinstall_test/1.0 autoinstall failed due to missing dependencies: dkms_noautoinstall_test.

Error! One or more modules failed to install during autoinstall.
Refer to previous errors for more information.
EOF
run_status_with_expected_output 'dkms_noautoinstall_test' << EOF
dkms_noautoinstall_test/1.0: added
EOF
run_status_with_expected_output 'dkms_dependencies_on_noautoinstall_test' << EOF
dkms_dependencies_on_noautoinstall_test/1.0: added
EOF

echo 'Removing the dependent test module'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_dependencies_on_noautoinstall_test -v 1.0 << EOF
Module dkms_dependencies_on_noautoinstall_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
Module dkms_dependencies_on_noautoinstall_test/1.0 is not built for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_dependencies_on_noautoinstall_test/1.0 completely from the DKMS tree.
EOF
remove_module_source_tree /usr/src/dkms_dependencies_on_noautoinstall_test-1.0

echo 'Removing the noautoinstall test module'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_noautoinstall_test -v 1.0 << EOF
Module dkms_noautoinstall_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
Module dkms_noautoinstall_test/1.0 is not built for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_noautoinstall_test/1.0 completely from the DKMS tree.
EOF
remove_module_source_tree /usr/src/dkms_noautoinstall_test-1.0

echo 'Checking that the environment is clean again'
check_no_dkms_test

fi  # autoinstall tests

if [[ ! $only || $only = exclusive ]]; then

############################################################################
echo '*** Testing modules with BUILD_EXCLUSIVE_* directives'
############################################################################

set_signing_message "dkms_test" "1.0"

echo 'Adding the build-exclusive test module by directory'
run_with_expected_output dkms add test/dkms_build_exclusive_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_build_exclusive_test/1.0/source -> /usr/src/dkms_build_exclusive_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_build_exclusive_test-1.0
run_status_with_expected_output 'dkms_build_exclusive_test' << EOF
dkms_build_exclusive_test/1.0: added
EOF

# Should this really fail?
echo '(Not) building the build-exclusive test module'
run_with_expected_error 77 dkms build -k "${KERNEL_VER}" -m dkms_build_exclusive_test -v 1.0 << EOF
Warning: The /var/lib/dkms/dkms_build_exclusive_test/1.0/${KERNEL_VER}/${KERNEL_ARCH}/dkms.conf
for module dkms_build_exclusive_test/1.0 includes BUILD_EXCLUSIVE directives
which do not match this kernel/arch/config for any modules.
This indicates that it should not be built.
EOF
run_status_with_expected_output 'dkms_build_exclusive_test' << EOF
dkms_build_exclusive_test/1.0: added
EOF

echo "Running dkms autoinstall (1 x skip)"
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
${SIGNING_PROLOGUE}
Autoinstall of module dkms_build_exclusive_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Warning: The /var/lib/dkms/dkms_build_exclusive_test/1.0/${KERNEL_VER}/${KERNEL_ARCH}/dkms.conf
for module dkms_build_exclusive_test/1.0 includes BUILD_EXCLUSIVE directives
which do not match this kernel/arch/config for any modules.
This indicates that it should not be built.

Autoinstall on ${KERNEL_VER} was skipped for module(s) dkms_build_exclusive_test.
EOF
run_status_with_expected_output 'dkms_build_exclusive_test' << EOF
dkms_build_exclusive_test/1.0: added
EOF

echo 'Adding the test module by directory'
run_with_expected_output dkms add test/dkms_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_test-1.0
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

echo "Running dkms autoinstall (1 x skip, 1 x pass)"
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
${SIGNING_PROLOGUE}
Autoinstall of module dkms_build_exclusive_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Warning: The /var/lib/dkms/dkms_build_exclusive_test/1.0/${KERNEL_VER}/${KERNEL_ARCH}/dkms.conf
for module dkms_build_exclusive_test/1.0 includes BUILD_EXCLUSIVE directives
which do not match this kernel/arch/config for any modules.
This indicates that it should not be built.

Autoinstall of module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Building module(s)... done.${SIGNING_MESSAGE}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Autoinstall on ${KERNEL_VER} succeeded for module(s) dkms_test.
Autoinstall on ${KERNEL_VER} was skipped for module(s) dkms_build_exclusive_test.
EOF
run_status_with_expected_output 'dkms_build_exclusive_test' << EOF
dkms_build_exclusive_test/1.0: added
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Unbuilding the test module'
run_with_expected_output dkms unbuild -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

echo 'Adding failing test module by directory'
run_with_expected_output dkms add test/dkms_failing_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_failing_test/1.0/source -> /usr/src/dkms_failing_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_failing_test-1.0

echo "Running dkms autoinstall (1 x skip, 1 x fail, 1 x pass) (expected error)"
run_with_expected_error 11 dkms autoinstall -k "${KERNEL_VER}" << EOF
${SIGNING_PROLOGUE}
Autoinstall of module dkms_build_exclusive_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Warning: The /var/lib/dkms/dkms_build_exclusive_test/1.0/${KERNEL_VER}/${KERNEL_ARCH}/dkms.conf
for module dkms_build_exclusive_test/1.0 includes BUILD_EXCLUSIVE directives
which do not match this kernel/arch/config for any modules.
This indicates that it should not be built.

Autoinstall of module dkms_failing_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Building module(s)...(bad exit status: 2)
Failed command:
make -j1 KERNELRELEASE=${KERNEL_VER} all <omitting possibly set CC/LD/... flags>

Error! Bad return status for module build on kernel: ${KERNEL_VER} (${KERNEL_ARCH})
Consult /var/lib/dkms/dkms_failing_test/1.0/build/make.log for more information.

Autoinstall of module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Building module(s)... done.${SIGNING_MESSAGE}
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Autoinstall on ${KERNEL_VER} succeeded for module(s) dkms_test.
Autoinstall on ${KERNEL_VER} was skipped for module(s) dkms_build_exclusive_test.
Autoinstall on ${KERNEL_VER} failed for module(s) dkms_failing_test(10).

Error! One or more modules failed to install during autoinstall.
Refer to previous errors for more information.
EOF

echo 'Removing failing test module'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_failing_test -v 1.0 << EOF
Module dkms_failing_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
Module dkms_failing_test/1.0 is not built for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_failing_test/1.0 completely from the DKMS tree.
EOF

remove_module_source_tree /usr/src/dkms_failing_test-1.0

echo 'Removing the test module'
run_with_expected_output dkms remove --all -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Deleting module dkms_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF

remove_module_source_tree /usr/src/dkms_test-1.0

echo 'Adding the build-exclusive dependencies test module by directory'
run_with_expected_output dkms add test/dkms_build_exclusive_dependencies_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_build_exclusive_dependencies_test/1.0/source -> /usr/src/dkms_build_exclusive_dependencies_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_build_exclusive_dependencies_test-1.0
run_status_with_expected_output 'dkms_build_exclusive_dependencies_test' << EOF
dkms_build_exclusive_dependencies_test/1.0: added
EOF

echo "Running dkms autoinstall (2 x skip, with dependency)"
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF
${SIGNING_PROLOGUE}
Autoinstall of module dkms_build_exclusive_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Warning: The /var/lib/dkms/dkms_build_exclusive_test/1.0/${KERNEL_VER}/${KERNEL_ARCH}/dkms.conf
for module dkms_build_exclusive_test/1.0 includes BUILD_EXCLUSIVE directives
which do not match this kernel/arch/config for any modules.
This indicates that it should not be built.

Autoinstall of module dkms_build_exclusive_dependencies_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Warning: The /var/lib/dkms/dkms_build_exclusive_dependencies_test/1.0/${KERNEL_VER}/${KERNEL_ARCH}/dkms.conf
for module dkms_build_exclusive_dependencies_test/1.0 includes BUILD_EXCLUSIVE directives
which do not match this kernel/arch/config for any modules.
This indicates that it should not be built.

Autoinstall on ${KERNEL_VER} was skipped for module(s) dkms_build_exclusive_test dkms_build_exclusive_dependencies_test.
EOF
run_status_with_expected_output 'dkms_build_exclusive_test' << EOF
dkms_build_exclusive_test/1.0: added
EOF
run_status_with_expected_output 'dkms_build_exclusive_dependencies_test' << EOF
dkms_build_exclusive_dependencies_test/1.0: added
EOF

echo 'Removing the build-exclusive dependencies test module'
run_with_expected_output dkms remove --all -m dkms_build_exclusive_dependencies_test -v 1.0 << EOF
Deleting module dkms_build_exclusive_dependencies_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_build_exclusive_dependencies_test' << EOF
EOF

remove_module_source_tree /usr/src/dkms_build_exclusive_dependencies_test-1.0

echo 'Removing the build-exclusive test module'
run_with_expected_output dkms remove --all -m dkms_build_exclusive_test -v 1.0 << EOF
Deleting module dkms_build_exclusive_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_build_exclusive_test' << EOF
EOF

remove_module_source_tree /usr/src/dkms_build_exclusive_test-1.0

############################################################################
echo '*** Testing per-module BUILD_EXCLUSIVE directives'
############################################################################

echo 'Adding per-module config test module'
run_with_expected_output dkms add test/dkms_per_module_config_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_per_module_config_test/1.0/source -> /usr/src/dkms_per_module_config_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_per_module_config_test-1.0
run_status_with_expected_output 'dkms_per_module_config_test' << EOF
dkms_per_module_config_test/1.0: added
EOF

echo 'Testing per-module config test module build (should be excluded due to per-module restrictions)'
run_with_expected_error 77 dkms build -k "${KERNEL_VER}" -m dkms_per_module_config_test -v 1.0 << EOF
Warning: The /var/lib/dkms/dkms_per_module_config_test/1.0/${KERNEL_VER}/${KERNEL_ARCH}/dkms.conf
for module dkms_per_module_config_test/1.0 includes BUILD_EXCLUSIVE directives
which do not match this kernel/arch/config for any modules.
This indicates that it should not be built.
EOF
run_status_with_expected_output 'dkms_per_module_config_test' << EOF
dkms_per_module_config_test/1.0: added
EOF

echo 'Removing per-module config test module'
run_with_expected_output dkms remove --all -m dkms_per_module_config_test -v 1.0 << EOF
Deleting module dkms_per_module_config_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_per_module_config_test' << EOF
EOF
remove_module_source_tree /usr/src/dkms_per_module_config_test-1.0

echo 'Adding per-module kernel version test module'
run_with_expected_output dkms add test/dkms_per_module_kernel_version_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_per_module_kernel_version_test/1.0/source -> /usr/src/dkms_per_module_kernel_version_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_per_module_kernel_version_test-1.0
run_status_with_expected_output 'dkms_per_module_kernel_version_test' << EOF
dkms_per_module_kernel_version_test/1.0: added
EOF

echo 'Testing per-module kernel version test module build (should be excluded due to kernel version restrictions)'
run_with_expected_error 77 dkms build -k "${KERNEL_VER}" -m dkms_per_module_kernel_version_test -v 1.0 << EOF
Warning: The /var/lib/dkms/dkms_per_module_kernel_version_test/1.0/${KERNEL_VER}/${KERNEL_ARCH}/dkms.conf
for module dkms_per_module_kernel_version_test/1.0 includes BUILD_EXCLUSIVE directives
which do not match this kernel/arch/config for any modules.
This indicates that it should not be built.
EOF
run_status_with_expected_output 'dkms_per_module_kernel_version_test' << EOF
dkms_per_module_kernel_version_test/1.0: added
EOF

echo 'Removing per-module kernel version test module'
run_with_expected_output dkms remove --all -m dkms_per_module_kernel_version_test -v 1.0 << EOF
Deleting module dkms_per_module_kernel_version_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_per_module_kernel_version_test' << EOF
EOF
remove_module_source_tree /usr/src/dkms_per_module_kernel_version_test-1.0

echo 'Adding per-module config exclusive test module'
run_with_expected_output dkms add test/dkms_per_module_config_exclusive_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_per_module_config_exclusive_test/1.0/source -> /usr/src/dkms_per_module_config_exclusive_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_per_module_config_exclusive_test-1.0
run_status_with_expected_output 'dkms_per_module_config_exclusive_test' << EOF
dkms_per_module_config_exclusive_test/1.0: added
EOF

echo 'Testing per-module config exclusive test module build (one should be built, one not)'
run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_per_module_config_exclusive_test -v 1.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.
Signing module /var/lib/dkms/dkms_per_module_config_exclusive_test/1.0/build/dkms_per_module_config_exclusive_test_mod1.ko
EOF
run_status_with_expected_output 'dkms_per_module_config_exclusive_test' << EOF
dkms_per_module_config_exclusive_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF

echo 'Removing per-module config exclusive test module'
run_with_expected_output dkms remove --all -m dkms_per_module_config_exclusive_test -v 1.0 << EOF

Deleting module dkms_per_module_config_exclusive_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_per_module_config_exclusive_test' << EOF
EOF
remove_module_source_tree /usr/src/dkms_per_module_config_exclusive_test-1.0

echo 'Checking that the environment is clean again'
check_no_dkms_test

fi  # exclusive tests

if [[ ! $only || $only = os-release ]]; then

############################################################################
echo '*** Testing os-release detection'
############################################################################

echo "Backing up /etc/os-release and /usr/lib/os-release"
osrelease_cleanup() {
    rm -f _os-release
    mv _etc-os-release /etc/os-release &>/dev/null || :
    mv _usrlib-os-release /usr/lib/os-release &>/dev/null || :
}

for f in /etc/os-release /usr/lib/os-release; do
    if [[ -e "$f" ]]; then
        cp --preserve=all -f "$f" _os-release
        break
    fi
done
[[ -f _os-release ]] || { echo >&2 "Error: file os-release not found"; exit 1; }
trap osrelease_cleanup EXIT

mv_osrelease() {
    if [[ -f "$1" ]]; then
       mv "$1" "$2" || { echo >&2 "Error: could not move os-release $1"; exit 1; }
    fi
}
mv_osrelease "/etc/os-release" "_etc-os-release"
mv_osrelease "/usr/lib/os-release" "_usrlib-os-release"

echo "Adding the dkms_test-1.0 module with no os-release files (expected error)"
run_with_expected_error 4 dkms add test/dkms_test-1.0 << EOF

Error! System is missing os-release file.
EOF

echo "Creating /etc/os-release"
cp -f _os-release /etc/os-release
echo "Adding the dkms_test-1.0 module with file /etc/os-release"
run_with_expected_output dkms add test/dkms_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_test-1.0
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

echo 'Removing dkms_test module'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
Module dkms_test/1.0 is not built for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_test/1.0 completely from the DKMS tree.
EOF

remove_module_source_tree /usr/src/dkms_test-1.0

echo "Deleting /etc/os-release"
rm -f /etc/os-release

echo "Creating /usr/lib/os-release"
cp -f _os-release /etc/os-release
echo "Adding the dkms_test-1.0 module with file /usr/lib/os-release"
run_with_expected_output dkms add test/dkms_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_test-1.0
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

echo 'Removing dkms_test module'
run_with_expected_output dkms remove -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...
Module dkms_test/1.0 is not built for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_test/1.0 completely from the DKMS tree.
EOF

remove_module_source_tree /usr/src/dkms_test-1.0

echo "Deleting /usr/lib/os-release"
rm -f /usr/lib/os-release

echo "Restoring /etc/os-release and /usr/bin/os-release"
osrelease_cleanup
trap tmpdir_cleanup EXIT

echo 'Checking that the environment is clean again'
check_no_dkms_test

fi  # os-release tests

if [[ ! $only || $only = incomplete ]]; then

############################################################################
echo '*** Testing '"'incomplete'"' status'
############################################################################

echo 'Adding the test module by directory'
run_with_expected_output dkms add test/dkms_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_test-1.0
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

echo 'Building the test module'
set_signing_message "dkms_test" "1.0"
run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF

echo 'Installing the test module'
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Making the built/installed module "incomplete"'
rm "/var/lib/dkms/dkms_test/1.0/${KERNEL_VER}/${KERNEL_ARCH}/module/dkms_test.ko${mod_compression_ext}"
# if the module didn't exist in the build tree it probably wasn't installed either
rm "/lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}"
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed (Built modules are missing in the kernel modules folder)
EOF

echo 'Uninstalling the "incomplete" test module'
run_with_expected_output dkms uninstall -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Module dkms_test.ko${mod_compression_ext} was not found within /lib/modules/${KERNEL_VER}/
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built (Built modules are missing in the kernel modules folder)
EOF

echo 'Installing the "incomplete" test module (expected error)'
run_with_expected_error 6 dkms install -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF

Error! Missing module dkms_test in /var/lib/dkms/dkms_test/1.0/${KERNEL_VER}/${KERNEL_ARCH}/module
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built (Built modules are missing in the kernel modules folder)
EOF

echo 'Removing the "incomplete" test module with --all'
run_with_expected_output dkms remove --all -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF

echo 'Adding the test module by version'
run_with_expected_output dkms add -m dkms_test -v 1.0 << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0: added
EOF

echo 'Building the test module'
run_with_expected_output dkms build -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
EOF

echo 'Installing the test module'
run_with_expected_output dkms install -k "${KERNEL_VER}" -m dkms_test -v 1.0 << EOF
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.
EOF
run_status_with_expected_output 'dkms_test' << EOF
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Removing the test module with --all'
run_with_expected_output dkms remove --all -m dkms_test -v 1.0 << EOF
Module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Deleting module dkms_test/1.0 completely from the DKMS tree.
EOF
run_status_with_expected_output 'dkms_test' << EOF
EOF

remove_module_source_tree /usr/src/dkms_test-1.0

echo 'Checking that the environment is clean again'
check_no_dkms_test

fi  # incomplete tests

if [[ ! $only || $only = broken ]]; then

############################################################################
echo '*** Testing '"'broken'"' status'
############################################################################

echo 'Adding the test module by directory'
run_with_expected_output dkms add test/dkms_test-1.0 << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_test-1.0

echo ' Removing symlink /var/lib/dkms/dkms_test/1.0/source'
rm /var/lib/dkms/dkms_test/1.0/source

echo 'Checking broken status'
run_with_expected_output dkms status dkms_test/1.0 << EOF
dkms_test/1.0: broken

Error! dkms_test/1.0: Missing the module source directory or the symbolic link pointing to it:
/var/lib/dkms/dkms_test/1.0/source
Manual intervention is required!
If this module version is no longer needed, you can remove the stale directory.
Otherwise, reinstall the package that provides its source.
EOF

echo 'Re-adding the test module'
run_with_expected_output dkms add dkms_test/1.0 << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0
EOF

echo ' Removing symlink /var/lib/dkms/dkms_test/1.0/source'
rm /var/lib/dkms/dkms_test/1.0/source

echo 'Building broken test module (expected error)'
run_with_expected_error 4 dkms build dkms_test/1.0 << EOF

Error! dkms_test/1.0 is broken!
Missing the source directory or the symbolic link pointing to it:
/var/lib/dkms/dkms_test/1.0/source
Manual intervention is required!
If this module version is no longer needed, you can remove the stale directory.
Otherwise, reinstall the package that provides its source.
EOF

echo 'Installing broken test module (expected error)'
run_with_expected_error 4 dkms install dkms_test/1.0 << EOF

Error! dkms_test/1.0 is broken!
Missing the source directory or the symbolic link pointing to it:
/var/lib/dkms/dkms_test/1.0/source
Manual intervention is required!
If this module version is no longer needed, you can remove the stale directory.
Otherwise, reinstall the package that provides its source.
EOF

echo 'Unbuild broken test module (expected error)'
run_with_expected_error 4 dkms unbuild dkms_test/1.0 << EOF

Error! dkms_test/1.0 is broken!
Missing the source directory or the symbolic link pointing to it:
/var/lib/dkms/dkms_test/1.0/source
Manual intervention is required!
If this module version is no longer needed, you can remove the stale directory.
Otherwise, reinstall the package that provides its source.
EOF

echo 'Uninstall broken test module (expected error)'
run_with_expected_error 4 dkms uninstall dkms_test/1.0 << EOF

Error! dkms_test/1.0 is broken!
Missing the source directory or the symbolic link pointing to it:
/var/lib/dkms/dkms_test/1.0/source
Manual intervention is required!
If this module version is no longer needed, you can remove the stale directory.
Otherwise, reinstall the package that provides its source.
EOF

echo 'Adding the multiver test module 1.0 by directory'
run_with_expected_output dkms add test/dkms_multiver_test/1.0 << EOF
Creating symlink /var/lib/dkms/dkms_multiver_test/1.0/source -> /usr/src/dkms_multiver_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_multiver_test-1.0

echo 'Checking broken status'
run_with_expected_output dkms status << EOF
dkms_multiver_test/1.0: added
dkms_test/1.0: broken

Error! dkms_test/1.0: Missing the module source directory or the symbolic link pointing to it:
/var/lib/dkms/dkms_test/1.0/source
Manual intervention is required!
If this module version is no longer needed, you can remove the stale directory.
Otherwise, reinstall the package that provides its source.
EOF

echo 'Remove broken test module (expected error)'
run_with_expected_error 4 dkms remove dkms_test/1.0 << EOF

Error! dkms_test/1.0 is broken!
Missing the source directory or the symbolic link pointing to it:
/var/lib/dkms/dkms_test/1.0/source
Manual intervention is required!
If this module version is no longer needed, you can remove the stale directory.
Otherwise, reinstall the package that provides its source.
EOF

echo 'Re-adding the test module'
run_with_expected_output dkms add dkms_test/1.0 << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0
EOF

remove_module_source_tree /usr/src/dkms_test-1.0/

echo 'Checking broken status'
run_with_expected_output dkms status << EOF
dkms_multiver_test/1.0: added
dkms_test/1.0: broken

Error! dkms_test/1.0: Missing the module source directory or the symbolic link pointing to it:
/var/lib/dkms/dkms_test/1.0/source
Manual intervention is required!
If this module version is no longer needed, you can remove the stale directory.
Otherwise, reinstall the package that provides its source.
EOF

echo 'Removing dkms_multiver_test'
dkms remove dkms_multiver_test/1.0 -k "${KERNEL_VER}" > /dev/null

echo 'Removing dkms_test'
rm -rf /var/lib/dkms/dkms_test/

echo 'Adding and building the test module by directory'
set_signing_message "dkms_test" "1.0"
run_with_expected_output dkms build test/dkms_test-1.0 -k "${KERNEL_VER}" << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0

${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
EOF

echo 'Adding and building the multiver test module 1.0 by directory'
set_signing_message "dkms_multiver_test" "1.0"
run_with_expected_output dkms build test/dkms_multiver_test/1.0 -k "${KERNEL_VER}" << EOF
Creating symlink /var/lib/dkms/dkms_multiver_test/1.0/source -> /usr/src/dkms_multiver_test-1.0

${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
EOF

echo ' Removing symlink /var/lib/dkms/dkms_multiver_test/1.0/source'
rm /var/lib/dkms/dkms_multiver_test/1.0/source

echo 'Adding and building the multiver test module 2.0 by directory'
set_signing_message "dkms_multiver_test" "2.0"
run_with_expected_output dkms build test/dkms_multiver_test/2.0 -k "${KERNEL_VER}" << EOF
Creating symlink /var/lib/dkms/dkms_multiver_test/2.0/source -> /usr/src/dkms_multiver_test-2.0

${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
EOF

echo 'Running dkms autoinstall'
run_with_expected_output dkms autoinstall -k "${KERNEL_VER}" << EOF

Error! dkms_multiver_test/1.0 is broken! Missing the source directory or the symbolic link pointing to it:
/var/lib/dkms/dkms_multiver_test/1.0/source
Manual intervention is required!
If this module version is no longer needed, you can remove the stale directory.
Otherwise, reinstall the package that provides its source.
Autoinstall of module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH})
Installing /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Autoinstall on ${KERNEL_VER} succeeded for module(s) dkms_test.
EOF
run_with_expected_output dkms status << EOF
dkms_multiver_test/1.0: broken

Error! dkms_multiver_test/1.0: Missing the module source directory or the symbolic link pointing to it:
/var/lib/dkms/dkms_multiver_test/1.0/source
Manual intervention is required!
If this module version is no longer needed, you can remove the stale directory.
Otherwise, reinstall the package that provides its source.
dkms_multiver_test/2.0, ${KERNEL_VER}, ${KERNEL_ARCH}: built
dkms_test/1.0, ${KERNEL_VER}, ${KERNEL_ARCH}: installed
EOF

echo 'Removing all modules'
echo ' Removing the test module'
run_with_expected_output dkms remove dkms_test/1.0 -k "${KERNEL_VER}" << EOF
Module dkms_test/1.0 for kernel ${KERNEL_VER} (${KERNEL_ARCH}):
Before uninstall, this module version was ACTIVE on this kernel.
Deleting /lib/modules/${KERNEL_VER}/${expected_dest_loc}/dkms_test.ko${mod_compression_ext}
Running depmod... done.

Deleting module dkms_test/1.0 completely from the DKMS tree.
EOF

echo ' Removing the multi_ver_test 2.0 module'
run_with_expected_output dkms remove -m dkms_multiver_test -v 2.0 -k "${KERNEL_VER}" << EOF
Module dkms_multiver_test/2.0 is not installed for kernel ${KERNEL_VER} (${KERNEL_ARCH}). Skipping...

Deleting module dkms_multiver_test/2.0 completely from the DKMS tree.
EOF

remove_module_source_tree /usr/src/dkms_test-1.0 /usr/src/dkms_multiver_test-?.0
echo ' Removing directories: /var/lib/dkms/dkms_test/ /var/lib/dkms/dkms_multiver_test'
rm -rf /var/lib/dkms/dkms_test/ /var/lib/dkms/dkms_multiver_test

echo 'Checking that the environment is clean again'
check_no_dkms_test

fi  # broken tests

if [[ ! $only || $only = tarball ]]; then

############################################################################
echo '*** Testing mktarball/ldtarball with multiple kernels'
############################################################################

# Fake kernels are copies of the real build. ldtarball loads kernels in glob
# order, which depends on the locale, so name the fake ones such that they sort
# before the real one under any collation (a suffix of ${KERNEL_VER} does not).
TARBALL_FAKE_KERNELS=("0.0.1-dkms-tarball" "0.0.2-dkms-tarball")
TARBALL_KERNELS=("${TARBALL_FAKE_KERNELS[@]}" "${KERNEL_VER}")
TARBALL_LOCATION="${tmpdir}/dkms_test-1.0.dkms.tar.gz"

# Each kernel/arch directory gets a marker naming its kernel, so that
# directories mixed up by mktarball/ldtarball can be detected.
check_tarball_markers() {
    local k
    local marker
    for k in "${TARBALL_KERNELS[@]}"; do
        marker="/var/lib/dkms/dkms_test/1.0/${k}/${KERNEL_ARCH}/tarball_marker"
        if ! [[ -f "${marker}" ]] ; then
            echo >&2 "Error: ${marker} not found"
            exit 1
        fi
        if [[ "$(cat "${marker}")" != "${k}" ]] ; then
            echo >&2 "Error: ${marker} contains '$(cat "${marker}")' instead of '${k}'"
            exit 1
        fi
    done
}

echo 'Adding and building the test module by directory'
set_signing_message "dkms_test" "1.0"
run_with_expected_output dkms build test/dkms_test-1.0 -k "${KERNEL_VER}" << EOF
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0

${SIGNING_PROLOGUE}
Building module(s)... done.${SIGNING_MESSAGE}
EOF

echo ' Creating fake builds for kernels' "${TARBALL_FAKE_KERNELS[@]}"
for k in "${TARBALL_FAKE_KERNELS[@]}"; do
    mkdir -p "/var/lib/dkms/dkms_test/1.0/${k}"
    cp -R "/var/lib/dkms/dkms_test/1.0/${KERNEL_VER}/${KERNEL_ARCH}" "/var/lib/dkms/dkms_test/1.0/${k}/"
done
for k in "${TARBALL_KERNELS[@]}"; do
    echo "${k}" > "/var/lib/dkms/dkms_test/1.0/${k}/${KERNEL_ARCH}/tarball_marker"
done

echo 'Making a tarball for multiple kernels'
run_with_expected_output dkms mktarball -m dkms_test -v 1.0 -k "${TARBALL_KERNELS[0]}" -k "${TARBALL_KERNELS[1]}" -k "${TARBALL_KERNELS[2]}" --archive "${TARBALL_LOCATION}" << EOF
Marking modules for ${TARBALL_KERNELS[0]} (${KERNEL_ARCH}) for archiving...
Marking modules for ${TARBALL_KERNELS[1]} (${KERNEL_ARCH}) for archiving...
Marking modules for ${TARBALL_KERNELS[2]} (${KERNEL_ARCH}) for archiving...

Marking /var/lib/dkms/dkms_test/1.0/source for archiving...

Tarball location: ${TARBALL_LOCATION}
EOF

echo ' Removing the test module from the DKMS tree and the source tree'
rm -rf /var/lib/dkms/dkms_test/
remove_module_source_tree /usr/src/dkms_test-1.0

echo 'Loading the tarball for multiple kernels'
run_with_expected_output dkms ldtarball "${TARBALL_LOCATION}" << EOF

Loading tarball for dkms_test/1.0
Loading /var/lib/dkms/dkms_test/1.0/${TARBALL_KERNELS[0]}/${KERNEL_ARCH}...
Loading /var/lib/dkms/dkms_test/1.0/${TARBALL_KERNELS[1]}/${KERNEL_ARCH}...
Loading /var/lib/dkms/dkms_test/1.0/${TARBALL_KERNELS[2]}/${KERNEL_ARCH}...
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_test-1.0
check_tarball_markers

echo ' Removing symlink /var/lib/dkms/dkms_test/1.0/source and clobbering the markers'
rm /var/lib/dkms/dkms_test/1.0/source
for k in "${TARBALL_KERNELS[@]}"; do
    echo "stale" > "/var/lib/dkms/dkms_test/1.0/${k}/${KERNEL_ARCH}/tarball_marker"
done

echo 'Loading the tarball for multiple kernels with --force'
run_with_expected_output dkms ldtarball "${TARBALL_LOCATION}" --force << EOF

Loading tarball for dkms_test/1.0

Forcing install of dkms_test/1.0
Loading /var/lib/dkms/dkms_test/1.0/${TARBALL_KERNELS[0]}/${KERNEL_ARCH}...
Loading /var/lib/dkms/dkms_test/1.0/${TARBALL_KERNELS[1]}/${KERNEL_ARCH}...
Loading /var/lib/dkms/dkms_test/1.0/${TARBALL_KERNELS[2]}/${KERNEL_ARCH}...
Creating symlink /var/lib/dkms/dkms_test/1.0/source -> /usr/src/dkms_test-1.0
EOF
check_module_source_tree_created /usr/src/dkms_test-1.0
check_tarball_markers

echo 'Removing the test module'
rm -f "${TARBALL_LOCATION}"
remove_module_source_tree /usr/src/dkms_test-1.0
echo ' Removing directory /var/lib/dkms/dkms_test/'
rm -rf /var/lib/dkms/dkms_test/

echo 'Checking that the environment is clean again'
check_no_dkms_test

fi  # tarball tests

############################################################################

echo '*** All tests successful :)'

# vim: et:ts=4:sw=4
