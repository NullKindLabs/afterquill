import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import type { ToastMessage } from "../App";
import { errorMessage, invoke } from "../lib/bridge";
import { formatBytes } from "../lib/format";
import type { UpdaterView } from "../lib/types";

interface UpdaterControlProps {
  updater: UpdaterView;
  onChange: (view: UpdaterView) => void;
  onToast: (toast: ToastMessage) => void;
}

type PendingAction = "check" | "download" | "restart" | "open" | "dismiss" | null;

function updateVersion(updater: UpdaterView): string {
  return updater.update?.version ?? updater.currentVersion;
}

function progressText(updater: UpdaterView): string {
  const progress = updater.progress;
  if (!progress) return "";
  if (progress.total && progress.total > 0 && progress.percent != null) {
    return `${progress.percent}% · ${formatBytes(progress.downloaded)} of ${formatBytes(progress.total)}`;
  }
  return `${formatBytes(progress.downloaded)} downloaded`;
}

function tooltipFor(updater: UpdaterView): string {
  const base = `Afterquill ${updater.currentVersion}`;
  switch (updater.phase) {
    case "checking":
      // Background checks are completely silent (same tooltip/label as idle, no animation).
      return updater.checkingManual
        ? `${base} — Checking for updates…`
        : `${base} — Check for updates`;
    case "available":
      return `${base} — Update ${updateVersion(updater)} available`;
    case "downloading":
      return `${base} — Downloading update ${updateVersion(updater)} ${progressText(updater)}`.trim();
    case "ready":
      return `${base} — Update ${updateVersion(updater)} ready to restart`;
    case "upToDate":
      return `${base} — Up to date`;
    case "error":
      return `${base} — Update error. Open update details`;
    case "manual":
      return `${base} — Manual update. Open the official GitHub releases page`;
    default:
      return `${base} — Check for updates`;
  }
}

function accessibleLabelFor(updater: UpdaterView): string {
  const base = `Afterquill ${updater.currentVersion}`;
  switch (updater.phase) {
    case "checking":
      return updater.checkingManual
        ? `Checking for Afterquill updates. Current version ${updater.currentVersion}.`
        : `Check for Afterquill updates. Current version ${updater.currentVersion}.`;
    case "available":
      return `${base}. Version ${updateVersion(updater)} is available. Open update options.`;
    case "downloading":
      return `${base}. Downloading version ${updateVersion(updater)}. ${progressText(updater)}. Open update progress.`;
    case "ready":
      return `${base}. Update ${updateVersion(updater)} is ready to restart. Open update options.`;
    case "upToDate":
      return `${base} is up to date. Open update details.`;
    case "error":
      return `${base}. Update error. Open details to retry.`;
    case "manual":
      return `${base}. Manual update required. Open the official GitHub releases page.`;
    default:
      return `Check for Afterquill updates. Current version ${updater.currentVersion}.`;
  }
}

function manualCopy(updater: UpdaterView): string {
  switch (updater.manualReason) {
    case "deb":
      return "This Linux .deb install updates manually. Download the latest .deb package from the official GitHub releases page; Afterquill never runs a privileged package install automatically.";
    case "notConfigured":
      return "Automatic updates are not configured in this build. Download the latest release from the official GitHub releases page.";
    case "missingManifest":
      return "This release does not include a signed in-app update manifest for this platform. Download it manually from the official GitHub releases page.";
    case "unverifiedManifest":
      return "This release does not have a trusted signed update asset for this install. Download it manually from the official GitHub releases page.";
    default:
      return "This install updates manually. Download the latest release from the official GitHub releases page.";
  }
}

function RefreshIcon({ spinning }: { spinning: boolean }) {
  return (
    <svg
      className={`updater-icon ${spinning ? "is-spinning" : ""}`}
      viewBox="0 0 16 16"
      width="14"
      height="14"
      aria-hidden="true"
      focusable="false"
    >
      <path
        d="M13.1 6.1A5.5 5.5 0 1 0 13.4 9.4"
        fill="none"
        stroke="currentColor"
        strokeWidth="1.5"
        strokeLinecap="round"
      />
      <path
        d="M13.3 3.2v3.1h-3.1"
        fill="none"
        stroke="currentColor"
        strokeWidth="1.5"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
    </svg>
  );
}

function DownloadIcon() {
  return (
    <svg
      className="updater-icon"
      viewBox="0 0 16 16"
      width="14"
      height="14"
      aria-hidden="true"
      focusable="false"
    >
      <path
        d="M8 2.3v7.4M5.2 7l2.8 2.8L10.8 7M3.2 13h9.6"
        fill="none"
        stroke="currentColor"
        strokeWidth="1.5"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
    </svg>
  );
}

/** A release without a usable manifest can be fixed later, so the user may check again. */
function canCheckAgain(updater: UpdaterView): boolean {
  return (
    updater.phase === "manual" &&
    (updater.manualReason === "missingManifest" || updater.manualReason === "unverifiedManifest")
  );
}

export default function UpdaterControl({ updater, onChange, onToast }: UpdaterControlProps) {
  const [open, setOpen] = useState(false);
  const [pending, setPending] = useState<PendingAction>(null);
  const wrapRef = useRef<HTMLDivElement>(null);
  const buttonRef = useRef<HTMLButtonElement>(null);
  const popoverRef = useRef<HTMLDivElement>(null);

  const ariaLabel = useMemo(() => accessibleLabelFor(updater), [updater]);
  const tooltip = useMemo(() => tooltipFor(updater), [updater]);
  const spinning = updater.phase === "checking" && updater.checkingManual;
  const accent = updater.phase === "available" || updater.phase === "downloading" || updater.phase === "ready";
  const percent = updater.progress?.percent ?? null;

  useEffect(() => {
    if (!open) return;
    const onPointerDown = (event: MouseEvent) => {
      if (wrapRef.current && !wrapRef.current.contains(event.target as Node)) {
        setOpen(false);
      }
    };
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === "Escape") {
        event.stopPropagation();
        setOpen(false);
        buttonRef.current?.focus();
      }
    };
    document.addEventListener("mousedown", onPointerDown);
    document.addEventListener("keydown", onKeyDown, true);
    return () => {
      document.removeEventListener("mousedown", onPointerDown);
      document.removeEventListener("keydown", onKeyDown, true);
    };
  }, [open]);

  useEffect(() => {
    if (open) popoverRef.current?.focus();
  }, [open]);

  // A silent check can clear the state the popover was showing. Idle has nothing to show.
  useEffect(() => {
    if (open && updater.phase === "idle" && pending === null) setOpen(false);
  }, [open, pending, updater.phase]);

  const runManualCheck = useCallback(async () => {
    setOpen(true);
    setPending("check");
    try {
      const next = await invoke<UpdaterView>("updater_check", { manual: true });
      onChange(next);
    } catch (err) {
      setOpen(false);
      onToast({ headline: "Update check not started", detail: errorMessage(err), tone: "info" });
    } finally {
      setPending(null);
    }
  }, [onChange, onToast]);

  const runDownload = useCallback(async () => {
    setOpen(true);
    setPending("download");
    try {
      const next = await invoke<UpdaterView>("updater_download");
      onChange(next);
    } catch (err) {
      onToast({ headline: "Update not started", detail: errorMessage(err), tone: "info" });
    } finally {
      setPending(null);
    }
  }, [onChange, onToast]);

  const runRestart = useCallback(async () => {
    setPending("restart");
    try {
      await invoke("updater_restart");
    } catch (err) {
      onToast({ headline: "Update not installed", detail: errorMessage(err), tone: "error" });
    } finally {
      setPending(null);
    }
  }, [onToast]);

  const openReleasePage = useCallback(async () => {
    setOpen(false);
    setPending("open");
    try {
      await invoke("open_update_release_page");
    } catch (err) {
      onToast({ headline: "Could not open GitHub releases", detail: errorMessage(err), tone: "error" });
    } finally {
      setPending(null);
    }
  }, [onToast]);

  const dismiss = useCallback(async () => {
    setOpen(false);
    if (updater.phase !== "upToDate" && updater.phase !== "error") return;
    setPending("dismiss");
    try {
      const next = await invoke<UpdaterView>("updater_dismiss");
      onChange(next);
    } catch {
      // A transient dismiss failure leaves the next bootstrap/event to resync the view.
    } finally {
      setPending(null);
    }
  }, [onChange, updater.phase]);

  const handleTrigger = useCallback(() => {
    if (pending === "open" || pending === "restart") return;
    if (updater.phase === "manual" && !canCheckAgain(updater)) {
      void openReleasePage();
      return;
    }
    if (open) {
      setOpen(false);
      return;
    }
    switch (updater.phase) {
      case "idle":
      case "upToDate":
        void runManualCheck();
        break;
      case "checking":
        if (updater.checkingManual) {
          setOpen(true);
        } else {
          void runManualCheck();
        }
        break;
      case "available":
      case "downloading":
      case "ready":
      case "error":
      case "manual":
        setOpen(true);
        break;
    }
  }, [open, openReleasePage, pending, runManualCheck, updater]);

  const retry = () => {
    if (pending) return;
    if (updater.retry === "download") {
      void runDownload();
    } else if (updater.retry === "restart") {
      void runRestart();
    } else {
      void runManualCheck();
    }
  };

  const version = updateVersion(updater);
  const notes = updater.update?.notes?.trim() ?? "";
  const busy = Boolean(updater.busyReason);
  const opensDialog = updater.phase !== "manual" || canCheckAgain(updater);

  return (
    <div className={`updater-wrap ${open ? "is-open" : ""}`} ref={wrapRef}>
      <button
        ref={buttonRef}
        type="button"
        className={`updater-button ${accent ? "has-update" : ""} ${spinning ? "is-checking-manual" : ""}`}
        onClick={handleTrigger}
        disabled={pending === "open" || pending === "restart"}
        title={tooltip}
        aria-label={ariaLabel}
        aria-haspopup={opensDialog ? "dialog" : undefined}
        aria-expanded={opensDialog ? open : undefined}
        aria-busy={spinning ? true : undefined}
        data-updater-phase={updater.phase}
        data-updater-spinning={spinning ? "true" : "false"}
      >
        {accent ? <DownloadIcon /> : <RefreshIcon spinning={spinning} />}
      </button>

      {open && (
        <div
          ref={popoverRef}
          className="updater-popover"
          role="dialog"
          aria-labelledby="updater-popover-title"
          tabIndex={-1}
        >
          {updater.phase === "checking" && (
            <>
              <h2 id="updater-popover-title" className="updater-title">
                Checking for updates…
              </h2>
              <p className="updater-copy">Looking for a signed Afterquill release. Current version {updater.currentVersion}.</p>
              <div className="updater-actions">
                <button type="button" className="button small quiet" onClick={() => setOpen(false)}>
                  Close
                </button>
              </div>
            </>
          )}

          {updater.phase === "available" && (
            <>
              <h2 id="updater-popover-title" className="updater-title">
                Afterquill {version} is available
              </h2>
              <p className="updater-version">You have {updater.currentVersion}. Signed update for this install.</p>
              <div className="updater-notes" aria-label={`Release notes for ${version}`}>
                {notes ? notes : "No release notes were provided for this version."}
              </div>
              <div className="updater-actions">
                <button type="button" className="button small primary" onClick={() => void runDownload()} disabled={pending !== null || busy}>
                  Update
                </button>
                <button type="button" className="button small" onClick={() => setOpen(false)} disabled={pending !== null}>
                  Later
                </button>
              </div>
              {busy && <p className="updater-hint">Finish the current dictation or review before starting the update.</p>}
              <p className="updater-hint">Nothing installs until you choose Update and then Restart.</p>
            </>
          )}

          {updater.phase === "downloading" && (
            <>
              <h2 id="updater-popover-title" className="updater-title">
                Downloading Afterquill {version}
              </h2>
              <p className="updater-version">{progressText(updater) || "Starting download…"}</p>
              <div
                className="updater-progress"
                role="progressbar"
                aria-label={`Downloading Afterquill ${version}`}
                aria-valuemin={0}
                aria-valuemax={100}
                aria-valuenow={percent ?? undefined}
              >
                <span style={{ width: `${percent ?? 0}%` }} />
              </div>
              <div className="updater-actions">
                <button type="button" className="button small" onClick={() => setOpen(false)}>
                  Close
                </button>
              </div>
              <p className="updater-hint">The signed package is verified before it can be installed. Nothing changes while dictation is active.</p>
            </>
          )}

          {updater.phase === "ready" && (
            <>
              <h2 id="updater-popover-title" className="updater-title">
                Update ready to restart
              </h2>
              <p className="updater-version">
                Afterquill {version} was downloaded and its signature verified. Restart to finish updating from {updater.currentVersion}.
              </p>
              <div className="updater-actions">
                <button
                  type="button"
                  className="button small primary"
                  onClick={() => void runRestart()}
                  disabled={pending !== null || busy || pending === "restart"}
                >
                  Restart Afterquill
                </button>
                <button type="button" className="button small" onClick={() => setOpen(false)} disabled={pending !== null}>
                  Later
                </button>
              </div>
              {busy && (
                <p className="updater-hint" role="status">
                  Restart is paused until the current dictation or review is finished.
                </p>
              )}
            </>
          )}

          {updater.phase === "upToDate" && (
            <>
              <h2 id="updater-popover-title" className="updater-title">
                Afterquill is up to date
              </h2>
              <p className="updater-version">You have the latest available version, {updater.currentVersion}.</p>
              <div className="updater-actions">
                <button type="button" className="button small" onClick={() => void dismiss()} disabled={pending !== null}>
                  Close
                </button>
              </div>
            </>
          )}

          {updater.phase === "error" && (
            <>
              <h2 id="updater-popover-title" className="updater-title">
                {updater.update ? "Update could not finish" : "Couldn't check for updates"}
              </h2>
              <p className="updater-error" role="alert">
                {updater.error ?? "The update could not complete. Nothing was installed."}
              </p>
              <div className="updater-actions">
                <button type="button" className="button small primary" onClick={retry} disabled={pending !== null || busy}>
                  Retry
                </button>
                <button type="button" className="button small" onClick={() => void openReleasePage()} disabled={pending !== null}>
                  Open GitHub releases
                </button>
                <button type="button" className="button small quiet" onClick={() => void dismiss()} disabled={pending !== null}>
                  Close
                </button>
              </div>
              {busy && <p className="updater-hint">Finish the current dictation or review before retrying.</p>}
            </>
          )}

          {updater.phase === "manual" && (
            <>
              <h2 id="updater-popover-title" className="updater-title">
                Manual update
              </h2>
              <p className="updater-version">Afterquill {updater.currentVersion}</p>
              <p className="updater-copy">{manualCopy(updater)}</p>
              <div className="updater-actions">
                <button
                  type="button"
                  className="button small primary"
                  onClick={() => void openReleasePage()}
                  disabled={pending !== null}
                >
                  Open GitHub releases
                </button>
                {canCheckAgain(updater) && (
                  <button type="button" className="button small" onClick={() => void runManualCheck()} disabled={pending !== null || busy}>
                    Check again
                  </button>
                )}
                <button type="button" className="button small quiet" onClick={() => void dismiss()} disabled={pending !== null}>
                  Later
                </button>
              </div>
            </>
          )}
        </div>
      )}
    </div>
  );
}
