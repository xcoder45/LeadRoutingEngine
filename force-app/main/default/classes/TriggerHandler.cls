/**
 * Reusable trigger framework.
 *
 * Features:
 *  - Context based dispatch (before/after insert, update, delete, undelete)
 *  - Per-handler recursion guard (default max depth = 1)
 *  - Explicit bypass registry for data loads / integration scenarios
 *
 * Extend this class, override the lifecycle hooks you need, and invoke run()
 * from a one-line trigger:
 *
 *   trigger MyTrigger on MyObject (before insert, after update) {
 *       new MyTriggerHandler().run();
 *   }
 */
public abstract with sharing class TriggerHandler {
    private static final Integer MAX_RECURSION_DEPTH = 1;

    /** Handlers explicitly bypassed for the current transaction. */
    @TestVisible
    private static final Set<String> bypassedHandlers = new Set<String>();

    /** Current execution depth per handler, used to stop recursive DML. */
    private static final Map<String, Integer> executionDepth = new Map<String, Integer>();

    /**
     * Entry point. Safe to call from every trigger context.
     */
    public void run() {
        String handlerName = getHandlerName();

        if (bypassedHandlers.contains(handlerName)) {
            return;
        }
        if (isRecursive(handlerName)) {
            return;
        }

        enter(handlerName);
        try {
            if (Trigger.isBefore) {
                if (Trigger.isInsert) {
                    beforeInsert();
                } else if (Trigger.isUpdate) {
                    beforeUpdate();
                } else if (Trigger.isDelete) {
                    beforeDelete();
                }
            } else if (Trigger.isAfter) {
                if (Trigger.isInsert) {
                    afterInsert();
                } else if (Trigger.isUpdate) {
                    afterUpdate();
                } else if (Trigger.isDelete) {
                    afterDelete();
                } else if (Trigger.isUndelete) {
                    afterUndelete();
                }
            }
        } finally {
            exit(handlerName);
        }
    }

    /**
     * Unique name used in the bypass registry and recursion map.
     * Subclasses must override with their own class name.
     */
    public virtual String getHandlerName() {
        return 'TriggerHandler';
    }

    private Boolean isRecursive(String handlerName) {
        Integer depth = executionDepth.get(handlerName);
        return depth != null && depth >= MAX_RECURSION_DEPTH;
    }

    private void enter(String handlerName) {
        Integer depth = executionDepth.get(handlerName);
        executionDepth.put(handlerName, depth == null ? 1 : depth + 1);
    }

    private void exit(String handlerName) {
        Integer depth = executionDepth.get(handlerName);
        if (depth == null || depth <= 1) {
            executionDepth.remove(handlerName);
        } else {
            executionDepth.put(handlerName, depth - 1);
        }
    }

    // ---------------------------------------------------------------------
    // Lifecycle hooks. Override only what the handler needs.
    // ---------------------------------------------------------------------

    protected virtual void beforeInsert() {
    }

    protected virtual void beforeUpdate() {
    }

    protected virtual void beforeDelete() {
    }

    protected virtual void afterInsert() {
    }

    protected virtual void afterUpdate() {
    }

    protected virtual void afterDelete() {
    }

    protected virtual void afterUndelete() {
    }

    // ---------------------------------------------------------------------
    // Bypass controls
    // ---------------------------------------------------------------------

    public static void bypass(String handlerName) {
        if (String.isNotBlank(handlerName)) {
            bypassedHandlers.add(handlerName);
        }
    }

    public static void clearBypass(String handlerName) {
        bypassedHandlers.remove(handlerName);
    }

    public static void clearAllBypasses() {
        bypassedHandlers.clear();
    }

    /**
     * Clears bypass and recursion state. Intended for tests and long-lived
     * async contexts where static state must be reset between scenarios.
     */
    @TestVisible
    public static void reset() {
        bypassedHandlers.clear();
        executionDepth.clear();
    }
}
