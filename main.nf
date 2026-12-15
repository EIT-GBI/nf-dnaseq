#!/usr/bin/env nextflow

//
// Modules loaded from local dir
//
include {PREPARE_SAMPLESHEET} from './modules/samplesheet/prepare/main.nf'

//
// Modules loaded from nf-mod-repos
//
include {FASTP_TRIM} from './modules/fastp/trim/main.nf'
include {FASTQC_FASTQC} from './modules/fastqc/fastqc/main.nf'
include {BWA_INDEX} from './modules/bwa/index/main.nf'
include {BWA_MEM} from './modules/bwa/mem/main.nf'
include {SAMTOOLS_INDEX} from './modules/samtools/index/main.nf'
include {SAMTOOLS_FAIDX} from './modules/samtools/faidx/main.nf'
include {SAMTOOLS_FLAGSTAT} from './modules/samtools/flagstat/main.nf'
include {PARABRICKS_FQ2BAM} from './modules/parabricks/fq2bam/main.nf'
include {PARABRICKS_DEEPVARIANT} from './modules/parabricks/deepvariant/main.nf'
include {PARABRICKS_MUTECTCALLER} from './modules/parabricks/mutectcaller/main.nf'
include {BEDTOOLS_BIGWIG} from './modules/bedtools/bigwig/main.nf'
include {BCFTOOLS_CONSENSUS} from './modules/bcftools/consensus/main.nf'
include {BCFTOOLS_CALL} from './modules/bcftools/call/main.nf'
include {BCFTOOLS_CSV} from './modules/bcftools/csv/main.nf'
include {BCFTOOLS_VCF} from './modules/bcftools/vcf/main.nf'
include {refFasta; bwaIndexFor; bwaIndexExists; faidxFor; faidxExists} from './modules/utils/references.nf'

//
// Parameter validation against nextflow_schema.json (nf-schema plugin)
//
include {validateParameters} from 'plugin/nf-schema'


workflow {

    main:

    // Validate every param against nextflow_schema.json before anything runs:
    // types, allowed values, required params, and the samplesheet's columns
    // (via assets/schema_input.json). The same schema is what a launch
    // platform reads to build its run form, so the two stay in step.
    validateParameters()

    // Some basic checks on the input parameters
    // These two were nested parameters until they were flattened. Nextflow
    // accepts an unknown params-file key without complaint, so a file still
    // carrying `alignment: device: gpu` would otherwise run on CPU in silence
    // - a slow surprise on a cluster, not an error. Catch it by name instead.
    if (params.containsKey('alignment')) {
        error "params.alignment is no longer used. 'alignment.device' is now the flat parameter 'alignment_device': in a params file write `alignment_device: 'gpu'`, and on the command line `--alignment_device gpu`."
    }
    if (params.containsKey('scripts')) {
        error "params.scripts is no longer used. 'scripts.py_samplesheet' is now the flat parameter 'scripts_py_samplesheet'."
    }

    if (!(params.alignment_device in ['cpu', 'gpu'])){
        error "Invalid value for params.alignment_device: ${params.alignment_device}. Use 'cpu' for bwa+samtools or 'gpu' for Parabricks."
    }

    if (!(params.trimmer in ['fastp', 'cutadapt'])){
        error "Invalid value for params.trimmer: ${params.trimmer}. Use 'fastp' or 'cutadapt'."
    }

    if (!params.reference_dir) {
        error "You must set params.reference_dir: the directory holding the reference genomes."
    }

    // Variant calling is optional. Accepts a real boolean from a -params-file,
    // and the 'true'/'false' string Nextflow hands over for
    // --skip_variant_calling on the command line.
    def skip_calling_value = "${params.skip_variant_calling}".toLowerCase()
    if (!(skip_calling_value in ['true', 'false'])) {
        error "Invalid value for params.skip_variant_calling: ${params.skip_variant_calling}. Use true or false."
    }
    def skip_variant_calling = (skip_calling_value == 'true')

    // Check if a samplesheet is provided, otherwise build one from the fastq directory and reference genome
    if (params.samplesheet) {
        samplesheet_ch = channel.fromPath(params.samplesheet, checkIfExists: true)
    }
    else if (params.fastq_dir && params.reference_genome) {
        PREPARE_SAMPLESHEET(
            file("${projectDir}/" + params.scripts_py_samplesheet), 
            file(params.fastq_dir), 
            params.reference_genome
            )
        samplesheet_ch = PREPARE_SAMPLESHEET.out.csv
    }
    else {
        error "You must provide either a samplesheet or a fastq directory and reference genome."
    }

    // Parse the variant callers parameter into a list. skip_variant_calling
    // empties it, which switches off every `if (... in callers)` branch below
    // in one go. The bcftools consensus goes with them: it is built from the
    // calls, so there is nothing to build a consensus from.
    def callers = []
    if (skip_variant_calling) {
        log.info "Variant calling is off (params.skip_variant_calling = true): no output from any caller, and no consensus."
    }
    else {
        callers = (params.variant_callers instanceof List)
            ? params.variant_callers
            : "${params.variant_callers}".tokenize(',')*.trim()
    }

    // variant_callers is exempt from schema validation, because it has two
    // valid spellings and a schema allows one type (see nextflow.config), so
    // its values are checked here instead - which covers both spellings. Left
    // unchecked, a typo like 'freebayes' matches none of the branches below
    // and the run finishes quietly having called no variants at all.
    def unknown_callers = callers - ['bcftools', 'deepvariant', 'mutect2', 'mutect']
    if (unknown_callers) {
        error "Invalid value(s) for params.variant_callers: ${unknown_callers.join(', ')}. Use any of bcftools, deepvariant, mutect2 - a list in a params file, or comma-separated on the command line."
    }

    def reference_dir = params.reference_dir

    // Publishable channels that only some branches produce. Declared up front so
    // the publish: section below always has something to assign.
    ch_trim_html   = channel.empty()
    ch_trim_log    = channel.empty()
    ch_dup_metrics = channel.empty()
    ch_bcf         = channel.empty()
    ch_vcf         = channel.empty()
    ch_csv         = channel.empty()
    ch_consensus   = channel.empty()
    ch_dv_vcf      = channel.empty()
    ch_mutect_vcf  = channel.empty()

    // Parse each row, splitting it into reads and reference channels
    reads_ch = samplesheet_ch
        .splitCsv(header: true)
        .map { row ->
            // Sequencing platform, which reaches the aligners' @RG read group
            // as PL. The samplesheet's optional `platform` column wins, since
            // one run can mix platforms; params.platform is the run-wide
            // fallback, and covers the --fastq_dir route, whose generated
            // samplesheet has no such column. With neither set the aligners
            // default to ILLUMINA, so existing samplesheets keep working.
            def meta = [id: row.sample, reference: row.reference]
            def platform = row.platform ?: params.platform
            if( platform )
                meta.platform = platform
            // R1/R2 may be left out, in which case the reads are looked up
            // in params.fastq_dir by sample name. The * after <sample>_ lets
            // Illumina's S number through (<sample>_S73_R1_001); the _ keeps
            // SAMPLE1 from matching SAMPLE10's files. The reads may sit
            // directly in fastq_dir (Illumina) or in a folder named after the
            // sample (Element's bases2fastq: Samples/<project>/<sample>/).
            if( row.R1 && row.R2 )
                return tuple(meta,
                             file(row.R1, checkIfExists: true),
                             file(row.R2, checkIfExists: true))
            if( !params.fastq_dir )
                error "Sample '${row.sample}' has no R1/R2 in the samplesheet: give both, or set params.fastq_dir to find them there."
            def reads = ['R1', 'R2'].collect { read ->
                def pattern = "${row.sample}_*${read}*.fastq.gz"
                def found = files("${params.fastq_dir}/${pattern}") +
                            files("${params.fastq_dir}/${row.sample}/${pattern}")
                if( found.size() != 1 )
                    error "Sample '${row.sample}': expected one ${pattern} in ${params.fastq_dir} or ${params.fastq_dir}/${row.sample}/, found ${found.size()}"
                found[0]
            }
            tuple(meta, reads[0], reads[1])
        }

    // Every distinct reference the samplesheet asks for
    ref_ch = reads_ch
        .map { meta, _r1, _r2 -> meta.reference }
        .unique()

    // Index each reference if it is not already: reuse what sits next to the
    // fasta, otherwise build it once per reference. Both indexes are handled
    // the same way, so a bare .fasta is enough to run the pipeline.
    bwa_branch = ref_ch.branch { reference ->
        ready:   bwaIndexExists(reference_dir, reference)
        missing: true
    }
    BWA_INDEX(bwa_branch.missing.map { reference -> refFasta(reference_dir, reference) })

    // tuple(fasta name, tuple(fasta, index files)) - keyed so samples can join it
    bwa_index_ch = bwa_branch.ready
        .map { reference -> bwaIndexFor(reference_dir, reference) }
        .mix(BWA_INDEX.out.index)
        .map { fasta, index_files -> tuple(fasta.name, tuple(fasta, index_files)) }

    // The .fai is needed by coverage and by every variant caller
    fai_branch = ref_ch.branch { reference ->
        ready:   faidxExists(reference_dir, reference)
        missing: true
    }
    SAMTOOLS_FAIDX(
        fai_branch.missing.map { reference -> tuple([id: reference], refFasta(reference_dir, reference)) }
    )

    // tuple(fasta name, tuple(fasta, fai))
    faidx_ch = fai_branch.ready
        .map { reference -> faidxFor(reference_dir, reference) }
        .mix(SAMTOOLS_FAIDX.out.fai.map { meta, fai -> tuple(refFasta(reference_dir, meta.id), fai) })
        .map { fasta, fai -> tuple(fasta.name, tuple(fasta, fai)) }

    // Trim the reads
    if (params.trimmer == 'fastp') {
        FASTP_TRIM(reads_ch)
        trimmed_ch   = FASTP_TRIM.out.reads     // tuple(meta, r1, r2)
        ch_trim_html = FASTP_TRIM.out.html
        ch_trim_log  = FASTP_TRIM.out.log
    }
    else if (params.trimmer == 'cutadapt') {
        // TODO implement cutadapt
        // trimmed_ch = CUTADAPT.out.reads
        error "Cutadapt trimming not implemented yet."
    }

    // QC on the trimmed reads
    FASTQC_FASTQC(trimmed_ch)

    // One bundle per reference: the fasta with every sibling index file. The
    // aligners stage them together, which matters for Parabricks - it resolves
    // --ref to a real path and expects the whole index beside it, the .fai
    // included.
    ref_bundle_ch = bwa_index_ch
        .combine(faidx_ch, by: 0)
        .map { key, bwa, faidx -> tuple(key, tuple(bwa[0], bwa[1] + [faidx[1]])) }

    // Pair every sample with the reference bundle for its own reference
    aln_in = trimmed_ch
        .map { meta, r1, r2 -> tuple(refFasta(reference_dir, meta.reference).name, meta, r1, r2) }
        .combine(ref_bundle_ch, by: 0)
        .multiMap { _key, meta, r1, r2, index ->
            reads: tuple(meta, r1, r2)
            index: index
        }

    if (params.alignment_device == 'gpu'){
        PARABRICKS_FQ2BAM(aln_in.reads, aln_in.index)
        bam_ch         = PARABRICKS_FQ2BAM.out.bam     // tuple(meta, bam, bai)
        ch_dup_metrics = PARABRICKS_FQ2BAM.out.dup_metrics
    }
    else {
        BWA_MEM(aln_in.reads, aln_in.index)
        SAMTOOLS_INDEX(BWA_MEM.out.bam)
        bam_ch = SAMTOOLS_INDEX.out.bam     // tuple(meta, bam, bai)
    }

    // Alignment metrics
    SAMTOOLS_FLAGSTAT(bam_ch.map { meta, bam, _bai -> tuple(meta, bam) })

    // Create bigwig files
    bigwig_in = bam_ch
        .map { meta, bam, bai -> tuple(refFasta(reference_dir, meta.reference).name, meta, bam, bai) }
        .combine(faidx_ch, by: 0)
        .multiMap { _key, meta, bam, bai, faidx ->
            reads: tuple(meta, bam, bai)
            fasta: faidx
        }
    BEDTOOLS_BIGWIG(bigwig_in.reads, bigwig_in.fasta)

    // One row per sample: was a track written, or skipped for zero coverage?
    // A sample with no coverage has no .bw, so this is where it shows up.
    ch_bigwig_status = BEDTOOLS_BIGWIG.out.status
        .map { _meta, tsv -> tsv }
        // sort by file name (= sample ID): `sort: true` means arrival order,
        // which follows task completion and so changes from run to run
        .collectFile(name: 'bigwig_status.tsv', keepHeader: true, skip: 1, sort: { f -> f.name })

    // Variant calling
    // bcftools
    if ('bcftools' in callers) {
        bcf_in = bam_ch
            .map { meta, bam, bai -> tuple(refFasta(reference_dir, meta.reference).name, meta, bam, bai) }
            .combine(faidx_ch, by: 0)
            .multiMap { _key, meta, bam, bai, faidx ->
                bam: tuple(meta, bam, bai)
                faidx: faidx
            }
        BCFTOOLS_CALL(bcf_in.bam, bcf_in.faidx)
        BCFTOOLS_VCF(BCFTOOLS_CALL.out.bcf)
        BCFTOOLS_CSV(BCFTOOLS_CALL.out.bcf)
        ch_bcf = BCFTOOLS_CALL.out.bcf
        ch_vcf = BCFTOOLS_VCF.out.vcf
        ch_csv = BCFTOOLS_CSV.out.csv
        
        cons_in = BCFTOOLS_CALL.out.bcf
            .map { meta, bcf, csi -> tuple(refFasta(reference_dir, meta.reference).name, meta, bcf, csi) }
            .combine(faidx_ch, by: 0)
            .multiMap { _key, meta, bcf, csi, faidx ->
                bcf:   tuple(meta, bcf, csi)
                faidx: faidx
            }
        BCFTOOLS_CONSENSUS(cons_in.bcf, cons_in.faidx)
        ch_consensus = BCFTOOLS_CONSENSUS.out.consensus
    }

    // deepvariant
    if ('deepvariant' in callers) {
        dv_in = bam_ch
            .map { meta, bam, bai -> tuple(refFasta(reference_dir, meta.reference).name, meta, bam, bai) }
            .combine(faidx_ch, by: 0)
            .multiMap { _key, meta, bam, bai, faidx ->
                bam: tuple(meta, bam, bai)
                faidx: faidx
            }
        PARABRICKS_DEEPVARIANT(dv_in.bam, dv_in.faidx)
        ch_dv_vcf = PARABRICKS_DEEPVARIANT.out.vcf
    }

    // mutect2
    if ('mutect2' in callers || 'mutect' in callers) {  
        mt_in = bam_ch
            .map { meta, bam, bai -> tuple(refFasta(reference_dir, meta.reference).name, meta, bam, bai) }
            .combine(faidx_ch, by: 0)
            .multiMap { _key, meta, bam, bai, faidx ->
                bam: tuple(meta, bam, bai)
                faidx: faidx
            }
        PARABRICKS_MUTECTCALLER(mt_in.bam, mt_in.faidx)
        ch_mutect_vcf = PARABRICKS_MUTECTCALLER.out.vcf
    }

    publish:
    samplesheet  = samplesheet_ch
    trimmed_html = ch_trim_html
    trimmed_log  = ch_trim_log
    fastqc_html  = FASTQC_FASTQC.out.html
    fastqc_zip   = FASTQC_FASTQC.out.zip
    flagstat     = SAMTOOLS_FLAGSTAT.out.flagstat
    alignment    = bam_ch
    dup_metrics  = ch_dup_metrics
    bigwig       = BEDTOOLS_BIGWIG.out.bigwig
    bigwig_status = ch_bigwig_status
    bcf          = ch_bcf
    vcf          = ch_vcf
    csv          = ch_csv
    consensus    = ch_consensus
    deepvariant  = ch_dv_vcf
    mutect       = ch_mutect_vcf
}

//
// Where each published output lands under the output directory
// (params.outdir, overridable with -output-dir / -o).
//
// Channels carrying tuple(meta, files...) are scanned recursively, so the meta
// map is ignored and every file in the tuple is published to the given path.
//
output {
    samplesheet  { path 'samplesheet'          }
    trimmed_html { path 'trimmed'              }
    trimmed_log  { path 'trimmed'              }
    fastqc_html  { path 'qc/fastqc'            }
    fastqc_zip   { path 'qc/fastqc'            }
    flagstat     { path 'qc/flagstat'          }
    alignment    { path 'alignment'            }
    dup_metrics  { path 'alignment'            }
    bigwig       { path 'bigwig'               }
    bigwig_status { path 'qc/bigwig'           }
    bcf          { path 'variants/bcftools/bcf'}
    vcf          { path 'variants/bcftools/vcf'}
    csv          { path 'variants/bcftools/csv'}
    consensus    { path 'consensus'            }
    deepvariant  { path 'variants/deepvariant/vcf'}
    mutect       { path 'variants/mutect/vcf'  }
}
