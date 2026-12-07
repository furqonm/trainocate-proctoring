import { useCallback, useState } from "react";
import { ExamInterface } from "./components/ExamInterface";
import { LoginCheckScreen } from "./components/LoginCheckScreen";
import { ResultSummaryScreen } from "./components/ResultSummaryScreen";
import { fetchQuestions, setAuthToken } from "./services/proctorApi";
import { startExamLockdown, unlockAndExit } from "./services/tauriBridge";
import type { ExamOutcome, ExamQuestion, ExamSession, ExamStage, OptionKey, SelectedDevices } from "./types/exam";

const OPTION_KEYS: OptionKey[] = ["A", "B", "C", "D"];

function shuffleArray<T>(items: T[]): T[] {
  const arr = [...items];
  for (let i = arr.length - 1; i > 0; i--) {
    const j = Math.floor(Math.random() * (i + 1));
    [arr[i], arr[j]] = [arr[j], arr[i]];
  }
  return arr;
}

/** Shuffle question order and A-B-C-D options while preserving original server key mapping for accurate grading. */
function shuffleExamQuestions(questions: ExamQuestion[]): ExamQuestion[] {
  return shuffleArray(questions).map((q) => {
    const shuffledOrigKeys = shuffleArray(OPTION_KEYS);
    const newOptions = {} as Record<OptionKey, string>;
    const optionMap = {} as Record<OptionKey, OptionKey>;
    OPTION_KEYS.forEach((displayKey, idx) => {
      const origKey = shuffledOrigKeys[idx];
      newOptions[displayKey] = q.options[origKey];
      optionMap[displayKey] = origKey;
    });
    return { ...q, options: newOptions, optionMap };
  });
}

export function App() {
  const [stage, setStage] = useState<ExamStage>("login");
  const [session, setSession] = useState<ExamSession | null>(null);
  const [selectedDevices, setSelectedDevices] = useState<SelectedDevices>({ videoDeviceId: "", audioDeviceId: "" });
  const [questions, setQuestions] = useState<ExamQuestion[]>([]);
  const [outcome, setOutcome] = useState<ExamOutcome | null>(null);

  // ID sudah diverifikasi server di LoginCheckScreen -> ambil soal -> kunci OS
  const handleStartExam = useCallback(async (verified: ExamSession, devices: SelectedDevices) => {
    setAuthToken(verified.token);
    const loaded = await fetchQuestions();
    await startExamLockdown();
    setSession(verified);
    setSelectedDevices(devices);
    setQuestions(shuffleExamQuestions(loaded));
    setStage("exam");
  }, []);

  const handleFinished = useCallback((result: ExamOutcome) => {
    setOutcome(result);
    setStage("summary");
  }, []);

  const handleUnlockAndExit = useCallback(async () => {
    await unlockAndExit();
  }, []);

  return (
    <>
      {stage === "login" && <LoginCheckScreen onStartExam={handleStartExam} />}

      {stage === "exam" && session && (
        <ExamInterface
          session={session}
          questions={questions}
          selectedDevices={selectedDevices}
          onFinished={handleFinished}
        />
      )}

      {stage === "summary" && outcome && <ResultSummaryScreen outcome={outcome} onEndAndUnlock={handleUnlockAndExit} />}
    </>
  );
}

export default App;
