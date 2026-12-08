#!/bin/bash -f
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/ops-common.sh"
ops_lock "$@"
#
# This script takes a parameter locating a data file.
# If the data file is a remote file, it downloads that file
# to a local file.  The data is then loaded into graph DB
# and this script takes responsibility for determining the
# "graph" and "version" needed for performing that load.
#
force=0
config=1
help=0
weekly=0
transform_only=0
commands=("print_env" "list" "remove" "patch" "metadata" "drop_ctrp_db" "init" "audit")

l_graph_db_type=${GRAPH_DB_TYPE:-"stardog"}
l_graph_db_home=""
l_graph_db_url=""
l_graph_db_username=""
l_graph_db_password=""
l_mount_dir=${LOCAL_MOUNT_DIR:-"/local"}

while [[ "$#" -gt 0 ]]; do
  case $1 in
  --help) help=1 ;;
  # use environment variable config (dev env)
  --noconfig)
    config=0
    ncflag="--noconfig"
    ;;
  # ignore errors AND replace the specified terminology/verison/graph
  --force) force=1 ;;
  # weekly not monthly
  --weekly) weekly=1 ;;
  # transform only
  --transform-only) transform_only=1 ;;
  *) arr=("${arr[@]}" "$1") ;;
  esac
  shift
done

print_help(){
  echo "Usage: $0 [--noconfig] [--force] [--weekly] [--transform-only] [--help] <data>"
  echo "  e.g. $0 /local/content/downloads/Thesaurus.owl --weekly --force"
  echo "  e.g. $0 ../../data/ncit_22.07c/ThesaurusInferred_forTS.owl"
  echo "  e.g. $0 https://evs.nci.nih.gov/ftp1/upload/ThesaurusInferred_forTS.zip"
  echo "  e.g. $0 s3://wci-us-west-2/NCI/Thesaurus/Thesaurus-260908-26.09a.owl --transform-only"
  echo "  e.g. $0 http://current.geneontology.org/ontology/go.owl"
  echo "  e.g. $0 /local/content/downloads/HGNC_202209.owl"
  echo "  e.g. $0 /local/content/downloads/chebi_213.owl"
  echo "  e.g. $0 /local/content/downloads/canmed_202506.owl --transform-only"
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

if [[ "${arr[0]}" != "remove" && "${arr[0]}" != "patch" && "${arr[0]}" != "metadata" && "${arr[0]}" != "audit" ]]; then
  if [[ ${#arr[@]} -ne 1 ]]; then
    print_help
  fi
elif [[ $help -eq 1 ]]; then
  print_help
fi

data=${arr[0]}
if command -v cygpath >/dev/null 2>&1 && [[ -e "$data" ]]; then
  data=$(cygpath -u "$data")
fi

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
  if [[ $l_graph_db_type == "jena" ]]; then
    if [[ -n $GRAPH_DB_URL ]]; then
      success=$(curl -s -f -o /dev/null -w "%{http_code}" "$GRAPH_DB_URL/$/server" | grep -q "200")
      if [[ $success -eq 0 ]]; then
        echo "Jena server is running"
      else
        echo "Jena server is not running"
      fi
    fi
  fi
  evsrestapi_operations_version=$(head -1 "$DIR"/../Makefile | perl -pe 's/.*=(.*)/\1/')
  echo "evsrestapi_operations_version=$evsrestapi_operations_version"
  print_completion
  exit 0
}

print_disk_usage(){
  df -h
  # if l_mount_dir is in df -h then get the %used. If --force is not set and disk usage is greater than 60% then exit with error
  if df -h | grep -q "$l_mount_dir"; then
    disk_usage=$(df -h | grep "$l_mount_dir" | awk '{print $5}' | sed 's/%//g')
    echo "Disk usage of $l_mount_dir is $disk_usage%"
    if [[ $force -eq 0 ]] && [[ $disk_usage -gt 60 ]]; then
      echo "ERROR: Disk usage of $l_mount_dir is greater than 60%. Exiting. Use --force to bypass this check."
      cleanup 1
    fi
  fi
  # if l_graph_db_home exists
  if [[ -n $l_graph_db_home ]]; then
    echo "Disk usage of $l_graph_db_home"
    du -h "$l_graph_db_home"/run/databases/ 2>/dev/null | sort -h
  fi
}

optimize_stardog_dbs() {
  for d in "${dbs[@]}"; do
    echo "  optimize_stardog_db ($d) ...$(/bin/date)"
    optimize_stardog_db "$d"
  done
}

cleanup_compacted_dirs(){
    db_dir="$l_graph_db_home/run/databases/$1"
    echo "  cleanup_compacted_dirs ($db_dir) ...$(/bin/date)"
    if [[ -d $db_dir ]]; then
      echo "    Checking for old version directories in $db_dir"
      version_dirs=()

      # Added "! -name '*-tmp'" to exclude temporary Jena directories
      while IFS= read -r dir; do
        version_dirs+=("$dir")
      done < <(find "$db_dir" -maxdepth 1 -type d -name "Data-*" ! -name "*-tmp" -print | sort)

      highest_dir=""
      if [[ ${#version_dirs[@]} -gt 0 ]]; then
        highest_dir="${version_dirs[${#version_dirs[@]}-1]}"
      fi

      echo "    Found ${#version_dirs[@]} version directories (excluding *-tmp)"
      echo "    Highest version directory: $highest_dir"

      for dir in "${version_dirs[@]}"; do
        if [[ "$dir" != "$highest_dir" ]]; then
          usage=$(lsof +D "$dir" 2>/dev/null)
          if [[ -z "$usage" ]]; then
            echo "      Deleting old version directory: $dir"
            rm -rf "$dir"
          else
            echo "      Directory $dir is in use. Skipping deletion."
          fi
        fi
      done
    else
      echo "    Database directory $db_dir does not exist. Skipping cleanup."
    fi
}

optimize_stardog_db() {
  optimize_db=$1
  if [[ $l_graph_db_type == "stardog" ]]; then
    echo "  optimize_stardog_db ($optimize_db) ...$(/bin/date)"
    "$l_graph_db_home/bin/stardog-admin" db optimize -n "$optimize_db" -u "$l_graph_db_username" -p "$l_graph_db_password" | sed 's/^/    /'
    if [[ $? -ne 0 ]]; then
      echo "    ERROR: Problem optimizing stardog ($optimize_db)"
      cleanup 1
    fi
  elif [[ $l_graph_db_type == "jena" ]]; then
    echo "    no optimize for jena"
  fi
}

compact_dbs() {
  for d in "${dbs[@]}"; do
    echo "  compact_db ($d) ...$(/bin/date)"
    cleanup_compacted_dirs "$d"
    compact_db "$d"
  done
}

can_compact_db(){
  task_count=$(curl -s -f "$l_graph_db_url/$/tasks" | jq '.[].finished' | grep -c null)
  if [[ $task_count -lt 4 ]]; then
    echo "0"
  else
    echo "1"
  fi
}

compact_db(){
  echo "  Compacting db $1 ...$(/bin/date)"
  compact_db=$(can_compact_db)
  echo "    Can compact_db=$compact_db"
  if [[ $compact_db == "1" ]] ; then
    echo "    Skipping compacting $1 ...$(/bin/date)"
    return
  fi
  if [[ $compact_db == "0" ]] && [[ $l_graph_db_type == "jena" ]] && [[ $terminology == "ncit" ]]; then
    echo "  compact jena ...$(/bin/date)"
    curl -XPOST -i -s -u "${l_graph_db_username}:$l_graph_db_password" -f "$l_graph_db_url/$/compact/$1?deleteOld=true"
    if [[ $? -ne 0 ]]; then
      # Do not fail the run. Just log the error
      echo "    ERROR: Problem compacting ($db)"
    fi
  fi
}

setup_configuration() {
  if [[ $config -eq 1 ]]; then
    ops_load_config 1 || exit 1
    echo "    config = $CONFIG_ENV_FILE"
  fi
}

setup() {
  mkdir -p "$INPUT_DIRECTORY"
  mkdir -p "$OUTPUT_DIRECTORY"
}

validate_setup() {
  if [[ $l_graph_db_type == "jena" ]]; then
    if [[ -z $GRAPH_DB_URL ]]; then
      echo "    ERROR: GRAPH_DB_URL is not set"
      exit 1
    else
      l_graph_db_url="$GRAPH_DB_URL"
    fi
  fi
  if [[ -n "$GRAPH_DB_HOME" ]]; then
    l_graph_db_home="$GRAPH_DB_HOME"
  elif [[ -n "$STARDOG_HOME" ]]; then
    l_graph_db_home="$STARDOG_HOME"
  else
    echo "Error: Both GRAPH_DB_HOME and STARDOG_HOME are not set."
    exit 1
  fi

  if [[ -n "$GRAPH_DB_USERNAME" ]]; then
    l_graph_db_username="$GRAPH_DB_USERNAME"
  elif [[ -n "$STARDOG_USERNAME" ]]; then
    l_graph_db_username="$STARDOG_USERNAME"
  else
    echo "Error: Both GRAPH_DB_USERNAME and STARDOG_USERNAME are not set."
    exit 1
  fi
  if [[ -n "$GRAPH_DB_PASSWORD" ]]; then
    l_graph_db_password="$GRAPH_DB_PASSWORD"
  elif [[ -n "$STARDOG_PASSWORD" ]]; then
    l_graph_db_password="$STARDOG_PASSWORD"
  else
    echo "Error: Both GRAPH_DB_PASSWORD and STARDOG_PASSWORD are not set."
    exit 1
  fi
  if [[ -z "$ES_SCHEME" || -z "$ES_HOST" || -z "$ES_PORT" ]]; then
    echo "  ERROR: ES_SCHEME, ES_HOST, or ES_PORT is not set."
    exit 1
  else
    ES="${ES_SCHEME}://${ES_HOST}:${ES_PORT}"
  fi
}

get_file_extension() {
  local extension=$(echo "$1" | perl -pe 's/.*\.//;')
  if [[ "x$extension" == "" ]]; then
    echo "    ERROR: unable to find file extension = $1"
    exit 1
  fi
  echo "$extension"
}

get_file_name() {
  echo "$1" | perl -pe 's/^.*\///; s/([^\.]+)\..{2,5}$/$1/;'
}

get_owl_files() {
  extension=$(get_file_extension "$1")
  if [[ $extension == "owl" ]]; then
    filenames=("$1")
  else
    filenames=()
  fi
  # Loop through all the owl files in $INPUT_DIRECTORY. Ignore the OWL specified as the first
  while IFS= read -r filename; do
    # Add filename to the array 
    [[ -z "$filename" ]] || filenames+=("$filename")
  done <<<"$(find "$INPUT_DIRECTORY" -maxdepth 1 -type f -name "*.owl" ! -name "*$2*" -print | sort)"
  printf '%s\n' "${filenames[@]}"
}

set_transformed_owl() {
  if [[ $? -ne 0 ]]; then
    echo "ERROR: failed to create $1 owl file"
    echo "$1 Script logs:"
    echo "$2"
    cleanup 1
  fi
  echo "$1 Script logs:"
  echo "$2"
  transformed_owl=$(echo "$2" | tail -1)
  echo "Generated owl file: $transformed_owl"
}

set_load_variables_of_transform() {
  echo "Setting up variables for the graph DB load. transformed owl file: $transformed_owl"
  if [[ ! -s $transformed_owl ]]; then
    echo "ERROR: Generated owl file is empty"
    cleanup 1
  fi
  # look up file ext again
  echo "  datafile:$datafile"
  if [[ ! $transformed_owl =~ f$$ ]]; then
    dataext=$(get_file_extension "$transformed_owl")
    datafile=$(get_file_name "$transformed_owl")
    mv "$transformed_owl" "$INPUT_DIRECTORY"/f$$."$datafile"."$dataext"
  else
    # When OWL file is extracted from compressed files, then it will already have the temp prefix. So strip that to find actual name and extension
    stripped_owl=${transformed_owl//f$$./}
    dataext=$(get_file_extension "$stripped_owl")
    datafile=$(get_file_name "$stripped_owl")
    echo "    after strip datafile:$datafile"
  fi
  file=$INPUT_DIRECTORY/f$$.$datafile.$dataext
  echo "    file = $file"
}

get_namespace() {
  echo $(grep -o 'xmlns="[^"]*"' "$1" | sed -e 's/xmlns="//g' -e 's/"//g' -e 's/#//g')
}

get_terminology() {
  lower_terminology=$(basename "$1" | sed 's/.owl//g; s/Ontology//; s/-//;' | tr '[:upper:]' '[:lower:]')
  if [[ $lower_terminology =~ "thesaurus" ]]; then
    echo "ncit"
  else
    #lower_terminology=$(basename "$1" | sed 's/.owl//g; s/Ontology//; s/-//;' | tr '[:upper:]' '[:lower:]')
    IFS='_' read -r -a array <<<"$lower_terminology"
    echo $array
  fi
}

get_version() {
  version=$(grep '<owl:versionInfo' "$1" | perl -pe 's/.*<owl:versionInfo[^>]*>(.*?)<\/owl:versionInfo>.*/\1/')
  if [[ -z "$version" ]]; then
    echo $(head -100 "$1" | grep 'owl:versionIRI' | perl -pe "s/.*\/(.*)\/$2.*/\1/")
  else
    echo $version
  fi
}

get_graph() {
  echo $(echo "$1" | sed -e "s/\.owl/_$2.owl/g")
}

get_data() {
  # If the file exists, copy it to /tmp preserving the extension
  if [[ -e $data ]]; then
    first_file_name="$INPUT_DIRECTORY"/f$$."$datafile"."$dataext"
    cp "$data" "$INPUT_DIRECTORY"/f$$."$datafile"."$dataext"

  # Otherwise, download it
  elif [[ $data = http* ]] || [[ $data = ftp* ]]; then
    IFS=',' read -r -a array <<<"$data"
    first_file_url=${array[0]}
    first_file_datafile=$(get_file_name "$first_file_url")
    first_file_dataext=$(get_file_extension "$first_file_url")
    first_file_name="$INPUT_DIRECTORY"/f$$."$first_file_datafile"."$first_file_dataext"
    for url in "${array[@]}"; do
      echo "    download = $url"
      datafile=$(get_file_name "$url")
      dataext=$(get_file_extension "$url")
      # there is no usable file name at the end of Canmed URLs. So using known string in the URL as file names
      if [[ $url == *"hcpcs"* ]]; then
        datafile="hcpcs"
        dataext="csv"
      fi
      if [[ $url == *"ndconc"* ]]; then
        datafile="ndconc"
        dataext="csv"
      fi
      echo "     download datafile:${datafile}"
      echo "     download dataext:${dataext}"
      # -L is so that we follow redirects. GO terminology url causes re-directs
      curl --fail -L -v -o "$INPUT_DIRECTORY"/f$$."$datafile"."$dataext" "$url" >/tmp/x.$$.log 2>&1
      if [[ $? -ne 0 ]]; then
        cat /tmp/x.$$.log | sed 's/^/    /;'
        echo "ERROR: problem downloading file"
        cleanup 1
      fi
      # Setting the terminology name as $datafile to get to the correct transformation
      if [[ $datafile == "ndconc" ]]; then
        datafile="canmed"
      fi
    done
  elif [[ $data = s3://* ]]; then
    first_file_datafile=$(get_file_name "$data")
    first_file_dataext=$(get_file_extension "$data")
    first_file_name="$INPUT_DIRECTORY"/f$$."$first_file_datafile"."$first_file_dataext"
    echo "    download = $data"
    if ! command -v aws >/dev/null 2>&1; then
      echo "ERROR: aws CLI is required to download $data"
      cleanup 1
    fi
    if ! aws s3 cp "$data" "$first_file_name"; then
      echo "ERROR: problem downloading file from S3"
      cleanup 1
    fi
  else
    echo "ERROR: $data is not local, http/ftp, or S3"
    cleanup 1
  fi
}

extract_zipped_files() {
  echo "  extracting files from $1 to $INPUT_DIRECTORY"
  if [ -f "$1" ]; then
    if [[ $dataext == "zip" ]]; then
      echo "    extracting zip file"
      unzip "$1" -d "$INPUT_DIRECTORY" || { echo "ERROR: Problem unzipping file $1"; cleanup 1; }
      first_file_name=$(find "$INPUT_DIRECTORY" -maxdepth 1 -type f -name "*.owl" | head -n 1)
      first_file_datafile=$(get_file_name "$first_file_name")
      first_file_dataext=$(get_file_extension "$first_file_name")
    fi
    if [[ $dataext == "gz" ]]; then
      echo "    extracting gz file"
      # Based on gz naming convention, assuming the first part of the gz file name is the owl file name.
      gunzip "$1" || { echo "ERROR: Problem unzipping file $1"; cleanup 1; }
      dataext=$(get_file_extension "$datafile")
      datafile=$(get_file_name "$datafile")
      first_file_datafile="$datafile"
      first_file_dataext="$dataext"
      first_file_name="$INPUT_DIRECTORY"/f$$."$first_file_datafile"."$first_file_dataext"
    fi
    if [[ $? -ne 0 ]]; then
      echo "ERROR: Problem unzipping file $1"
      cleanup 1
    fi
  else
    echo "  $1 does not exist. Exiting transformation"
    cleanup 1
  fi
}

apply_transformations() {
  local lower_datafile
  lower_datafile=$(echo "$datafile" | tr '[:upper:]' '[:lower:]')

  # Asserted NCIt OWL files require the legacy inference step before loading.
  # Already inferred Thesaurus files continue through the normal OWL path.
  if [[ $dataext == "owl" ]] && [[ $lower_datafile == *"thesaurus"* ]] &&
    [[ $lower_datafile != *"thesaurusinf"* ]] && [[ $lower_datafile != *"inferred"* ]]; then
    transformation_script=$DIR/transforms/ncit.sh
    echo "    Applying transformations for NCIt"
    script_output=$("$transformation_script" "$file" $$)
    set_transformed_owl "NCIt" "$script_output"
    set_load_variables_of_transform
  elif [[ ! -e $owl_file ]]; then
    echo "  Looking for transformations"
    IFS='_' read -r -a array <<<"$datafile"
    for terminology in "${array[@]}"; do
      echo "    Terminology from file name: $terminology"
      terminology_lower=$(echo "$terminology" | tr '[:upper:]' '[:lower:]')
      transformation_script=$DIR/transforms/"$terminology_lower".sh
      if [[ -e $transformation_script ]]; then
        echo "    Applying transformations for $terminology"
        script_output=$("$transformation_script" "$file" $$) || {
          echo "$script_output"
          echo "ERROR: failed to create $terminology owl file"
          cleanup 1
        }
        set_transformed_owl "$terminology" "$script_output"
        set_load_variables_of_transform
        break
      else
        echo "    No transformation script ($transformation_script) found"
      fi
    done
  else
    echo "  Found owl file: $owl_file"
    transformed_owl=$owl_file
    # The OWL file can either be extracted from a zip file or is native OWL file.
    # If extracted from zip file, we need to re-set the file name and extensions
    set_load_variables_of_transform
  fi
}

validate_owl_file() {
  # Verify that owl file is an owl file
  if [[ $dataext == "owl" ]] && [[ $(head -100 "$file" | grep -c owl:Ontology) -eq 0 ]]; then
    echo "ERROR: no owl:Ontology declaration in first 100 lines"
    cleanup 1
  fi
}

validate_and_populate_dbs(){
  echo "  Getting databases from configuration index ...$(/bin/date)"
  if [[ -z $(curl -s "$ES/configuration/_search?size=1" | jq -r '.hits.hits[0]') ]]; then
    echo "ERROR: configuration index does not exist. Run init.sh first."
    exit 1
  fi
  str_weekly_dbs=$(curl -s "$ES/configuration/_search" | jq -r '[.hits.hits[] | select(._source.weekly==true) | ._source.name] | join(",")')
  IFS=',' read -r -a weekly_dbs <<<"$str_weekly_dbs"
  if [[ $? -ne 0 ]]; then
      echo "ERROR: unexpected problem listing weekly databases. Try running init.sh first."
      exit 1
  fi
  if [[ ${#weekly_dbs[@]} -gt 1 ]]; then
    echo "ERROR: More than one weekly is not supported: $str_weekly_dbs"
    exit 1
  fi
  if [[ ${#weekly_dbs[@]} -eq 0 ]]; then
    echo "ERROR: No weekly database found in configuration index"
    exit 1
  fi
  str_non_weekly_dbs=$(curl -s "$ES/configuration/_search" | jq -r '[.hits.hits[] | select(._source.weekly==false) | ._source.name] | join(",")')
  IFS=',' read -r -a non_weekly_dbs <<<"$str_non_weekly_dbs"
  if [[ $? -ne 0 ]]; then
      echo "ERROR: unexpected problem listing non-weekly databases. Try running init.sh first."
      exit 1
  fi
  if [[ ${#non_weekly_dbs[@]} -gt 1 ]]; then
    echo "ERROR: More than one non-weekly is not supported: $str_non_weekly_dbs"
    exit 1
  fi
  if [[ ${#non_weekly_dbs[@]} -eq 0 ]]; then
    echo "ERROR: No non-weekly database found in configuration index"
    exit 1
  fi
  dbs=("${weekly_dbs[@]}" "${non_weekly_dbs[@]}")
  weekly_db=${weekly_dbs[0]}
  if [[ $weekly -eq 1 ]]; then
    db=${weekly_dbs[0]}
  else
    db=${non_weekly_dbs[0]}
  fi
  echo "  db: $db"
}

qa_owl_file() {
  if [[ $force -eq 1 ]]; then
    echo "  SKIP QA on $file ...$(/bin/date)"
  else
    echo "  Run QA on $file ...$(/bin/date)"
    "$DIR/stardog_qa.sh" "$terminology" "$file" "$weekly" "$INPUT_DIRECTORY" >/tmp/x.$$.log 2>&1
    if [[ $? -ne 0 ]]; then
      cat /tmp/x.$$.log | sed 's/^/    /;'
      echo "ERROR: QA errors, re-run with --force to bypass this"
      cleanup 1
    fi
  fi
}

check_if_version_exists() {
  # determine if there's a problem (duplicate graph/version)
  ct=$("$DIR/list.sh" $ncflag --quiet --graphdb | perl -pe 's/$l_graph_db_type/    /; s/\|/ /g;' | grep "$db.*$graph" | wc -l)
  if [[ $? -ne 0 ]]; then
    echo "ERROR: problem running list.sh"
    cleanup 1
  fi

  if [[ $ct -gt 0 ]] && [[ $force -eq 0 ]]; then
    echo "ERROR: graph is already loaded, use --force"
    cleanup 1
  fi
}

remove_graph() {
  echo "    Removing graph: $1. Db: $2"
  if [[ $l_graph_db_type == "stardog" ]]; then
    "$l_graph_db_home/bin/stardog" data remove -g "$1" "$2" -u "$l_graph_db_username" -p "$l_graph_db_password" | sed 's/^/    /'
  elif [[ $l_graph_db_type == "jena" ]]; then
    curl -i -s -u "${l_graph_db_username}:$l_graph_db_password" -f "$l_graph_db_url/$2/update" -d"update=DROP GRAPH <$1>"
  fi
  if [[ $? -ne 0 ]]; then
    echo "ERROR: Problem running $l_graph_db_type to remove graph $1($2)"
    cleanup 1
  fi
}

force_remove_graph() {
  # Remove data if $force is set (remove from both DBs)
  if [[ $force -eq 1 ]]; then
    echo "  Remove graph (force mode) ...$(/bin/date)"
    for d in "${dbs[@]}"; do
      remove_graph "$graph" "$d"
    done
  fi
}

load_data() {
  echo "  Load data ($db) ...$(/bin/date)"
  if [[ $l_graph_db_type == "stardog" ]]; then
    "$l_graph_db_home/bin/stardog" data add "$db" -g "$graph" "$file" -u "$l_graph_db_username" -p "$l_graph_db_password" | sed 's/^/    /'
  elif [[ $l_graph_db_type == "jena" ]]; then
    echo "    curl -i -s -u ${l_graph_db_username}:**** -f -X POST -H \"Content-Type: application/rdf+xml\" -T $file $l_graph_db_url/$db/data?graph=$graph"
    curl -i -s -u "${l_graph_db_username}:$l_graph_db_password" -f -X POST -H "Content-Type: application/rdf+xml" -T "$file" "$l_graph_db_url/$db/data?graph=$graph"
  fi
  if [[ $? -ne 0 ]]; then
    echo "ERROR: Problem loading $l_graph_db_type ($db)"
    cleanup 1
  fi
  # For monthly ncit, also load into weekly db
  if [[ $terminology == "ncit" ]] && [[ $weekly -eq 0 ]]; then
    echo "  Load data weekly_db ...$(/bin/date)"
    if [[ $l_graph_db_type == "stardog" ]]; then
      "$l_graph_db_home/bin/stardog" data add "$weekly_db" -g "$graph" "$file" -u "$l_graph_db_username" -p "$l_graph_db_password" | sed 's/^/    /'
    elif [[ $l_graph_db_type == "jena" ]]; then
      echo "    curl -i -s -u ${l_graph_db_username}:**** -f -X POST -H \"Content-Type: application/rdf+xml\" -T $file $l_graph_db_url/$weekly_db/data?graph=$graph"
      curl -i -s -u "${l_graph_db_username}:$l_graph_db_password" -f -X POST -H "Content-Type: application/rdf+xml" -T "$file" "$l_graph_db_url/$weekly_db/data?graph=$graph"
    fi
    if [[ $? -ne 0 ]]; then
      echo "ERROR: Problem loading $l_graph_db_type ($weekly_db)"
      cleanup 1
    fi
  fi
}

load_extra_owl_files() {
  # DUO has 2 OWL files. So load the other one (or others) as well.
  echo "  Loading other owl files in $INPUT_DIRECTORY"
  for of in "${owl_files[@]:1}"; do
    echo "    Loading $of"
    if [[ $l_graph_db_type == "stardog" ]]; then
      "$l_graph_db_home/bin/stardog" data add "$db" -g "$graph" "$of" -u "$l_graph_db_username" -p "$l_graph_db_password" | sed 's/^/    /'
    elif [[ $l_graph_db_type == "jena" ]]; then
      echo "    curl -i -s -u ${l_graph_db_username}:**** -f -X POST -H \"Content-Type: application/rdf+xml\" -T $of $l_graph_db_url/$db/data?graph=$graph"
      curl -i -s -u "${l_graph_db_username}:$l_graph_db_password" -f -X POST -H "Content-Type: application/rdf+xml" -T "$of" "$l_graph_db_url/$db/data?graph=$graph" > /dev/null
    fi
    if [[ $? -ne 0 ]]; then
      echo "ERROR: Problem loading $l_graph_db_type ($db)"
      cleanup 1
    fi
  done
}

remove_older_versions() {
  # Remove older versions here
  maxVersions=1
  if [[ $(grep -c maxVersions "$DIR/../config/metadata/$terminology.json") -gt 0 ]]; then
    maxVersions=$(grep maxVersions "$DIR/../config/metadata/$terminology.json" | perl -pe 's/.*\:\s*(\d+),.*/$1/;')
  fi
  echo "  Remove old monthly version (maxVersions=$maxVersions) ...$(/bin/date)"
  monthly_graphs=$("$DIR/list.sh" $ncflag --quiet --graphdb | grep -w $terminology | grep -w NCIT2 | awk -F\| '{print $5}' | sort)
  monthly_graphs_array=(${monthly_graphs})
  echo "  Found ${#monthly_graphs_array[@]} versions"
  if [[ ${#monthly_graphs_array[@]} -gt maxVersions ]]; then
    for graph_to_remove in "${monthly_graphs_array[@]:0:${#monthly_graphs_array[@]}-maxVersions}"; do
      remove_graph "$graph_to_remove" "NCIT2"
    done
  fi

  echo "  Remove old weekly versions (will keep only 1)...$(/bin/date)"
  weekly_graphs=$("$DIR/list.sh" $ncflag --quiet --graphdb | grep -w $terminology | grep -w "$weekly_db" | awk -F\| '{print $5}' | sort)
  weekly_graphs_array=(${weekly_graphs})
  for graph_to_remove in "${weekly_graphs_array[@]:0:${#weekly_graphs_array[@]}-1}"; do
    remove_graph "$graph_to_remove" "$weekly_db"
  done
}

cleanup() {
  # cleanup log files
  local code=$1
  /bin/rm "$DIR/f$$.$datafile.$dataext" /tmp/x.$$.log >/dev/null 2>&1

  # if there are work* directories in $DIR then remove an directories that are older than 30 days
  find "$DIR" -maxdepth 1 -type d -name "work*" -mtime +30 -exec /bin/rm -rf {} \; >/dev/null 2>&1
  if [ "$code" != "" ]; then
    exit $code
  else
    /bin/rm -rf "$WORK_DIRECTORY"
  fi
}

print_completion() {
  echo ""
  echo "--------------------------------------------------"
  echo "Finished ...$(/bin/date)"
  echo "--------------------------------------------------"
}

run_commands(){
  echo "Data:$data"
  # if $data starts with any command in $commands then call run_command.sh with all the arguments
  for command in "${commands[@]}"; do
    if [[ $data == $command* ]]; then
      echo "running command $data"
      if [[ $config -eq 1 ]]; then
        "$DIR/run_command.sh" "${arr[@]}" 2>&1
      else
        "$DIR/run_command.sh" --noconfig "${arr[@]}" 2>&1
      fi

      exit_code=$?
      if [[ $exit_code -ne 0 ]]; then
        echo "ERROR: run_command.sh failed with exit code $exit_code"
      fi
      cleanup $exit_code
    fi
  done
}

# Verify jq installed
jq --help >>/dev/null 2>&1
if [[ $? -eq 0 ]]; then
  jq="jq ."
else
  jq="python -m json.tool"
fi

# Set directory of this script so we can call relative scripts
DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)
if [[ "$DIR" == /cygdrive/* ]]; then DIR=$(echo "$DIR" | sed 's|^/cygdrive/\([a-zA-Z]\)/\(.*\)|\1:/\2|'); fi
WORK_DIRECTORY=$DIR/work_$$
INPUT_DIRECTORY=$WORK_DIRECTORY/input
OUTPUT_DIRECTORY=$WORK_DIRECTORY/output
echo "--------------------------------------------------"
echo "Starting ...$(/bin/date)"
echo "--------------------------------------------------"
echo "DIR = $DIR"
echo "data = $data"
echo "force = $force"
echo "weekly = $weekly"

echo "  setup_configuration...$(/bin/date)"
setup_configuration
l_graph_db_type=${GRAPH_DB_TYPE:-"stardog"}
l_graph_db_home=$GRAPH_DB_HOME
l_graph_db_username=$GRAPH_DB_USERNAME
l_graph_db_password=$GRAPH_DB_PASSWORD
echo "    GRAPH_DB_TYPE = $l_graph_db_type"
echo ""
print_disk_usage
if [[ $data == "optimize" ]]; then
  optimize_stardog_dbs
  print_completion
  exit 0
fi

echo "  setup...$(/bin/date)"
setup
validate_setup
run_commands
validate_and_populate_dbs

echo "  Put data in standard location - $INPUT_DIRECTORY ...$(/bin/date)"
dataext=$(get_file_extension "$data")
datafile=$(get_file_name "$data")
echo "  get_data...$(/bin/date)"
get_data
file="$INPUT_DIRECTORY"/f$$.$datafile.$dataext
echo "    file = $file"
if [[ $dataext == "zip" ]] || [[ $dataext == "gz" ]]; then
  extract_zipped_files "$file"
fi
echo "  first_file_name: $first_file_name"
echo "  first_file_datafile: $first_file_datafile"
owl_files=()
while IFS= read -r owl; do
  [[ -z "$owl" ]] || owl_files+=("$owl")
done < <(get_owl_files "$first_file_name" "$first_file_datafile")
printf '  owl_file:%s\n' "${owl_files[@]}"
if [ "${#owl_files[@]}" -gt 0 ]; then
  owl_file=${owl_files[0]}
fi
echo "  output from get_owl_file: $owl_file"
echo "  apply_transformations...$(/bin/date)"
apply_transformations
validate_owl_file
# determine graph/version
echo "  Determine graph and version ...$(/bin/date)"
namespace=$(get_namespace "$file")
echo "  Namespace of OWL file:$namespace"
terminology=$(get_terminology "$namespace")
echo "  Terminology:$terminology"
version=$(get_version "$file" "$terminology")
echo "  Version:$version"
graph=$(get_graph "$namespace" "$version")
echo "  Graph:$graph"

# if any of terminology, version, graph is empty, exit with error
if [[ -z $terminology || -z $version || -z $graph ]]; then
  echo "    ERROR: terminology, version, or graph is empty. terminology:$terminology version:$version graph:$graph"
  cleanup 1
fi

# Bail if transform only
if [[ $transform_only -eq 1 ]]; then
    echo "Transform complete, exiting"
    exit 0
fi

echo "  qa_owl_file...$(/bin/date)"
qa_owl_file
check_if_version_exists
force_remove_graph
echo "  load_data...$(/bin/date)"
load_data
load_extra_owl_files
remove_older_versions
optimize_stardog_db "$db"
compact_dbs
# For monthly ncit, also loaded into weekly db. So optimize
if [[ $terminology == "ncit" ]] && [[ $weekly -eq 0 ]]; then
  optimize_stardog_db "$weekly_db"
fi
cleanup
print_completion
