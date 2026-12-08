config=1
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/ops-common.sh"
ops_lock "$@"
DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)
if [[ "$DIR" == /cygdrive/* ]]; then DIR=$(echo "$DIR" | sed 's|^/cygdrive/\([a-zA-Z]\)/\(.*\)|\1:/\2|'); fi
PATCHES_DIRECTORY=$DIR/patches

print_help(){
  echo "Usage: $0 [--noconfig] [--help] <command> [options]"
  echo "  e.g. $0 print_env"
  echo "  e.g. $0 list"
  echo "  e.g. $0 remove ncit 20.09d --graphdb"
  echo "  e.g. $0 remove ncim 202102 --es"
  echo "  e.g. $0 remove --mapset NCIt_to_HGNC_Mapping"
  echo "  e.g. $0 patch 2.2.0"
  echo "  e.g. $0 metadata ncit 20.09d /local/content/downloads/ncit.json"
  echo "  e.g. $0 drop_ctrp_db"
  echo "  e.g. $0 init"
  echo "  e.g. $0 audit --csv load ncit"
  echo "  e.g. $0 list_compaction_tasks"
  exit 1
}

# if no arguments, print help
if [[ "$#" -eq 0 ]]; then
  print_help
fi

while [[ "$#" -gt 0 ]]; do
  case $1 in
  --noconfig)
    config=0
    ncflag="--noconfig"
    ;;
  --help) print_help ;;
  *) arr=("${arr[@]}" "$1") ;;
  esac
  shift
done

data="${arr[0]}"


setup_configuration() {
  if [[ $config -eq 1 ]]; then
    ops_load_config 1 || exit 1
    echo "    config = $CONFIG_ENV_FILE"
  fi
}

print_env(){
  echo "Printing Environment"
  echo "GRAPH_DB_TYPE=$GRAPH_DB_TYPE"
  echo "GRAPH_DB_HOME=$GRAPH_DB_HOME"
  echo "GRAPH_DB_URL=$GRAPH_DB_URL"
  echo "GRAPH_DB_USERNAME=$GRAPH_DB_USERNAME"
  echo "GRAPH_DB_PASSWORD=****"
  echo "STARDOG_HOME=$STARDOG_HOME"
  echo "STARDOG_USERNAME=$STARDOG_USERNAME"
  echo "STARDOG_PASSWORD=****"
  java -version
  if [[ $config -eq 1 ]]; then
    echo "Printing config file: $CONFIG_ENV_FILE"
    echo "Configuration values are omitted; inspect the protected file locally."
  fi
  if [[ -n $GRAPH_DB_URL ]]; then
    success=$(curl -s -f -o /dev/null -w "%{http_code}" "$GRAPH_DB_URL/$/server" | grep -q "200")
    if [[ $success -eq 0 ]]; then
      echo "Jena server is running"
    else
      echo "Jena server is not running"
    fi
  fi
  evsrestapi_operations_version=$(head -1 "$DIR"/../Makefile | perl -pe 's/.*=(.*)/\1/')
  echo "evsrestapi_operations_version=$evsrestapi_operations_version"
  print_completion
  exit 0
}

run_list_command(){
    # call list.sh to check DBs exist. If not, that script will create them.
    # Note that there is a security restriction in Fuseki that only allows localhost host name to call admin endpoints.
    if [[ $config -eq 1 ]]; then
      GRAPH_HOST=localhost "$DIR"/list.sh 2>&1
    else
      GRAPH_HOST=localhost "$DIR"/list.sh --noconfig 2>&1
    fi
    if [[ $? -ne 0 ]]; then
      echo "ERROR: problem running list.sh"
      exit 1
    fi
    print_completion
    exit 0
}

run_remove_command(){
    echo "  Running remove.sh ...$(/bin/date)"
    
    # Check if --mapset flag is present
    mapset_flag=0
    for token in "${arr[@]}"; do
        if [[ $token == "--mapset" ]]; then
            mapset_flag=1
            break
        fi
    done
    

    # Validate arguments based on mapset flag
    if [[ $mapset_flag -eq 1 ]]; then
        # For mapset removal, we need exactly 3 arguments: "remove", "--mapset", "<mapset_code>"
        if [ ${#arr[@]} -ne 3 ]; then
            echo "Usage: $0 [--noconfig] [--help] remove --mapset <mapset_code>"
            echo "  e.g. $0 remove --mapset NCIt_to_HGNC_Mapping"
            exit 1
        fi
    else
        # For terminology removal, we need exactly 4 arguments: "remove", "<terminology>", "<version>", "<flag>"
        if [ ${#arr[@]} -ne 4 ]; then
            echo "Usage: $0 [--noconfig] [--help] remove [--graphdb] [--es] <terminology> <version>"
            echo "  e.g. $0 remove ncit 20.09d --graphdb"
            echo "  e.g. $0 remove ncim 202102 --es"
            exit 1
        fi
    fi

    # Build the remove arguments array (excluding "remove")
    remove_args=()
    for token in "${arr[@]}"; do
        if [[ $token == "remove" ]]; then
            continue
        fi
        # add the token to the remove arguments array
        remove_args+=("$token")
    done
    
    # print all remove args for debugging
    echo "    remove.sh arguments: ${remove_args[@]}"
    
    # Call remove.sh with the arguments
    "$DIR/remove.sh" $ncflag "${remove_args[@]}" 2>&1
    exit_code=$?
    if [[ $exit_code -ne 0 ]]; then
        echo "ERROR: remove.sh failed with exit code $exit_code"
        exit $exit_code
    fi
    print_completion
    exit 0
}
run_metadata_command(){
    echo "  Running metadata.sh ...$(/bin/date)"
    if [ ${#arr[@]} -ne 4 ]; then
        echo "Usage: $0 [--noconfig] [--help] metadata <terminology> <version> <config>"
        echo "  e.g. $0 metadata ncit 2106e ../path/to/ncit.json"
        echo "  e.g. $0 metadata ncit 2106e https://example.com/path/to/ncit.json"
        echo "  e.g. $0 metadata ncim 202102 ../path/to/ncim.json"
        exit 1
    fi
    for token in "${arr[@]}"; do
      if [[ $token == "metadata" ]]; then
        continue
      fi
      # add the token to the metadata arguments array
      metadata_args+=("$token")
    done
    # print all remove args
    "$DIR/metadata.sh" $ncflag "${metadata_args[@]}" 2>&1
    exit_code=$?
    if [[ $exit_code -ne 0 ]]; then
      echo "ERROR: metadata.sh failed with exit code $exit_code"
      exit $exit_code
    fi
    print_completion
    exit 0
}

run_patch_command(){
    echo "  Running patch run.sh ...$(/bin/date)"

    for token in "${arr[@]}"; do
      if [[ $token == "patch" ]]; then
        continue
      fi
      # add the token to the remove arguments array
      patch_args+=("$token")
    done
    if [[ ${#patch_args[@]} -lt 1 ]]; then
      echo "ERROR: No patch version specified"
      exit 1
    fi
    # A patch version names a directory under patches/, never a path.
    if [[ ! "${patch_args[0]}" =~ ^[A-Za-z0-9._-]+$ || "${patch_args[0]}" == *..* ]]; then
      echo "ERROR: Invalid patch version ${patch_args[0]}"
      exit 1
    fi
    l_patches_directory=$PATCHES_DIRECTORY/${patch_args[0]}
    # check if patches directory exists
    if [[ ! -d "$l_patches_directory" ]]; then
      echo "ERROR: Patches directory ${l_patches_directory} does not exist"
      exit 1
    fi
    # call run.sh in patches directory.
    "$l_patches_directory/run.sh" $ncflag "${patch_args[@]:1}" 2>&1
    exit_code=$?
    if [[ $exit_code -ne 0 ]]; then
      echo "ERROR: $l_patches_directory/run.sh failed with exit code $exit_code"
      exit $exit_code
    fi
    print_completion
    exit 0
}

run_drop_ctrp_db() {
    echo "    Dropping CTRP DB ...`/bin/date`"
    curl -i -s -f -X DELETE "$GRAPH_DB_URL/$/datasets/CTRP" > /dev/null 2>&1
    if [[ $? -ne 0 ]]; then
        echo "Error occurred when dropping CTRP database. Response:$_"
        exit 1
    fi
    exit 0
}

run_init() {
    echo "    Dropping CTRP DB ...`/bin/date`"
    # run init.sh to create default DBs
    "$DIR"/init.sh "$ncflag" 2>&1
    if [[ $? -ne 0 ]]; then
        echo "Error occurred when dropping CTRP database. Response:$_"
        exit 1
    fi
    exit 0
}

run_audit_command(){
    echo "  Running audit.sh ...$(/bin/date)"
    audit_args=()
    for token in "${arr[@]}"; do
      if [[ $token == "audit" ]]; then
        continue
      fi
      audit_args+=("$token")
    done
    "$DIR/audit.sh" $ncflag "${audit_args[@]}" 2>&1
    exit_code=$?
    if [[ $exit_code -ne 0 ]]; then
      echo "ERROR: audit.sh failed with exit code $exit_code"
      exit $exit_code
    fi
    print_completion
    exit 0
}

list_compaction_tasks(){
  echo "Listing compaction tasks ..."
  curl -i -X GET "$GRAPH_DB_URL/$/tasks"
}

run_commands(){
  case $data in
    print_env|list|drop_ctrp_db|init|list_compaction_tasks)
      if [[ ${#arr[@]} -ne 1 ]]; then
        echo "ERROR: $data does not accept arguments" >&2
        exit 1
      fi
      ;;
    remove|patch|metadata|audit) ;;
    *)
      echo "ERROR: Unknown command: $data" >&2
      print_help >&2
      ;;
  esac

  case $data in
    print_env) print_env ;;
    list) run_list_command ;;
    remove) run_remove_command ;;
    patch) run_patch_command ;;
    drop_ctrp_db) run_drop_ctrp_db ;;
    metadata) run_metadata_command ;;
    init) run_init ;;
    audit) run_audit_command ;;
    list_compaction_tasks) list_compaction_tasks ;;
  esac
}

print_completion() {
  echo ""
  echo "--------------------------------------------------"
  echo "Finished ...$(/bin/date)"
  echo "--------------------------------------------------"
}

run_commands "$@"
